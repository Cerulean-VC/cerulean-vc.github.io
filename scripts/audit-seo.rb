# frozen_string_literal: true

# Validate a built site without network requests.
# Run from the site root: bundle exec ruby scripts/audit-seo.rb
require "date"
require "json"
require "nokogiri"
require "set"
require "uri"
require "yaml"

ROOT = File.expand_path("..", __dir__)
BUILD = File.join(ROOT, "_site")

def check(condition, message)
  abort("FAIL: #{message}") unless condition
end

def yaml(text)
  YAML.safe_load(text, :permitted_classes => [Date, Time], :aliases => true) || {}
end

def front_matter(file)
  yaml(File.read(file).split(/^---\s*$\n?/, 3)[1].to_s)
end

def meta(document, key)
  nodes = document.css("meta").select { |node| [node["name"], node["property"]].include?(key) }
  check(nodes.size == 1, "expected exactly one #{key} tag")
  nodes.first["content"]
end

config = yaml(File.read(File.join(ROOT, "_config.yml")))
origin = config.fetch("url")
brand = config.fetch("title")
organization_id = "#{origin}/#organization"
website_id = "#{origin}/#website"
check(File.directory?(BUILD), "build the site first")
check(File.read(File.join(BUILD, "CNAME")).strip == URI(origin).host, "built custom domain changed")
check(!File.exist?(File.join(BUILD, "scripts")), "verification scripts leaked into the site")
check(!File.exist?(File.join(BUILD, "README.md")), "repository README leaked into the site")

documents = Dir.glob("#{BUILD}/**/*.html").to_h do |file|
  [file, Nokogiri::HTML(File.read(file))]
end
content = documents.reject { |_file, document| document.at_css('meta[http-equiv="refresh"]') }
redirects = documents.size - content.size
titles = []
descriptions = []
canonicals = Set.new
notes = {}
long_titles = []
long_descriptions = []
link_count = 0

def local_target(url, base_url, origin)
  uri = URI.join(base_url, url)
  return unless uri.host == URI(origin).host && %w[http https].include?(uri.scheme)

  path = URI::DEFAULT_PARSER.unescape(uri.path)
  file = File.expand_path(".#{path}", BUILD)
  check(file.start_with?("#{BUILD}/") || file == BUILD, "local link escapes output: #{url}")
  file = File.join(file, "index.html") if File.directory?(file)
  [file, uri.fragment]
end

content.each do |file, document|
  path = file.delete_prefix(BUILD)
  title_nodes = document.css("head title")
  check(title_nodes.size == 1 && !title_nodes.first.text.strip.empty?, "#{path}: title")
  title = title_nodes.first.text
  description = meta(document, "description")
  check(!description.to_s.strip.empty?, "#{path}: empty description")
  check(document.css("h1").size == 1, "#{path}: H1 count")
  headings = document.css("h1,h2,h3,h4,h5,h6").map { |node| node.name[1].to_i }
  check(headings.each_cons(2).all? { |a, b| b <= a + 1 }, "#{path}: skipped heading level")
  check(document.css("img").all? { |node| node.key?("alt") }, "#{path}: missing image alt")
  canonical_nodes = document.css('link[rel="canonical"]')
  check(canonical_nodes.size == 1, "#{path}: canonical count")
  canonical = canonical_nodes.first["href"]
  expected = origin + path.sub(%r{/index\.html$}, "/")
  check(canonical == expected, "#{path}: canonical URL")
  check(meta(document, "og:url") == canonical, "#{path}: OG URL differs from canonical")
  %w[og:description twitter:description].each do |key|
    check(meta(document, key) == description, "#{path}: #{key} differs from description")
  end
  check(meta(document, "og:title") == meta(document, "twitter:title"), "#{path}: social titles differ")
  check(meta(document, "og:image") == meta(document, "twitter:image"), "#{path}: social images differ")
  check(meta(document, "twitter:card") == "summary_large_image", "#{path}: sharing card")
  %w[og:image:alt twitter:image:alt].each do |key|
    check(!meta(document, key).to_s.empty?, "#{path}: #{key}")
  end
  image_file, = local_target(meta(document, "og:image"), canonical, origin)
  check(image_file && File.file?(image_file), "#{path}: social image missing")

  scripts = document.css('script[type="application/ld+json"]')
  check(scripts.size == 1, "#{path}: structured-data block count")
  data = JSON.parse(scripts.first.text)
  check(data["@context"] == "https://schema.org", "#{path}: schema context")
  graph = data.fetch("@graph")
  check(graph.map { |node| node["@id"] }.uniq.size == graph.size, "#{path}: duplicate schema identity")
  organization = graph.find { |node| node["@id"] == organization_id }
  website = graph.find { |node| node["@id"] == website_id }
  page = graph.find { |node| node["@id"] == "#{canonical}#content" }
  check(organization && organization["@type"] == "Organization" && organization["name"] == brand,
        "#{path}: publisher identity")
  check(organization["sameAs"] == config.fetch("social").fetch("links"), "#{path}: organization links")
  check(website && website["@type"] == "WebSite", "#{path}: website identity")
  [website, page].each do |node|
    check(node && node.dig("publisher", "@id") == organization_id, "#{path}: publisher reference")
  end
  check(page["url"] == canonical && page["description"] == description, "#{path}: page schema")
  check(page.dig("isPartOf", "@id") == website_id, "#{path}: website reference")
  check(page["name"] == meta(document, "og:title"), "#{path}: schema/social headline mismatch")
  if page["@type"] == "BlogPosting"
    check(meta(document, "og:type") == "article", "#{path}: article sharing type")
    check(page["headline"] == document.at_css("h1").text, "#{path}: headline differs from H1")
    check(page["datePublished"] == meta(document, "article:published_time"), "#{path}: publication metadata")
    check(page["dateModified"] == meta(document, "article:modified_time"), "#{path}: modification metadata")
    check(Date.iso8601(page["dateModified"]) >= Date.iso8601(page["datePublished"]), "#{path}: date order")
    authors = page.fetch("author")
    check(authors.is_a?(Array) && !authors.empty?, "#{path}: author list")
    check(authors.map { |a| a["name"] }.join(" & ") == meta(document, "author"), "#{path}: author byline")
    authors.each do |author|
      institutional = author["name"] == brand
      check(author["@type"] == (institutional ? "Organization" : "Person"), "#{path}: author type")
      if institutional
        check(author["@id"] == organization_id, "#{path}: institutional identity")
      else
        target, fragment = local_target(author.fetch("url"), canonical, origin)
        check(documents.fetch(target).css("[id]").any? { |node| node["id"] == fragment }, "#{path}: author anchor")
        check(author["sameAs"].is_a?(Array) && !author["sameAs"].empty?, "#{path}: author profile")
      end
    end
    notes[File.basename(File.dirname(file))] = [page, title]
  end
  if path == "/404.html"
    check(meta(document, "robots").include?("noindex"), "404 must be excluded from indexing")
  else
    check(!document.css('meta[name="robots"]').any? { |node| node["content"].include?("noindex") },
          "#{path}: content blocked from indexing")
    canonicals.add(canonical)
    titles << title
    descriptions << description
  end
  long_titles << [path, title.length] if title.length > 60
  long_descriptions << [path, description.length] if description.length > 160
end

documents.each do |file, document|
  base = origin + file.delete_prefix(BUILD).sub(%r{/index\.html$}, "/")
  document.css("a[href], img[src], script[src], link[href]").each do |node|
    url = node["href"] || node["src"]
    target = local_target(url, base, origin)
    next unless target

    local_file, fragment = target
    check(File.file?(local_file), "#{base}: missing local target #{url}")
    if fragment && !fragment.empty? && documents[local_file]
      destination = documents[local_file]
      # Portfolio sector hashes select filters rather than DOM anchors.
      valid = destination.css("[id], [data-area]").any? do |element|
        [element["id"], element["data-area"]].include?(URI::DEFAULT_PARSER.unescape(fragment))
      end
      check(valid, "#{base}: missing fragment #{url}")
    end
    link_count += 1
  end
end

source_notes = Dir.glob("#{ROOT}/_notes/*.md").reject { |file| front_matter(file)["published"] == false }
check(notes.size == source_notes.size, "source/generated note count differs")
source_notes.each do |file|
  source = front_matter(file)
  page, title = notes.fetch(File.basename(file, ".md"))
  check(page["headline"] == source.fetch("title"), "#{file}: visible title changed")
  check(title == "#{source.fetch('seo_title')} | #{brand}", "#{file}: search title not consumed")
  check(Date.iso8601(page["datePublished"]) == Date.parse(source.fetch("date").to_s), "#{file}: publication-date contract")
  check(Date.iso8601(page["dateModified"]) == Date.parse(source.fetch("last_modified_at").to_s), "#{file}: modification date")
  Array(source["redirect_from"]).each do |old_path|
    target, = local_target(old_path, "#{origin}/", origin)
    redirect = documents.fetch(target)
    check(redirect.at_css('meta[http-equiv="refresh"]'), "#{file}: legacy redirect missing")
    check(redirect.at_css('link[rel="canonical"]')["href"] == page["url"], "#{file}: legacy redirect target")
  end
end
check(titles.uniq.size == titles.size, "duplicate content titles")
check(descriptions.uniq.size == descriptions.size, "duplicate content descriptions")
sitemap = Nokogiri::XML(File.read("#{BUILD}/sitemap.xml")).remove_namespaces!
entries = sitemap.css("url")
check(entries.map { |node| node.at_css("loc").text }.to_set == canonicals, "sitemap coverage differs")
check(entries.size == canonicals.size, "duplicate sitemap entry")
entries.each do |entry|
  url = entry.at_css("loc").text
  document = content.fetch(local_target(url, "#{origin}/", origin).first)
  page = JSON.parse(document.at_css('script[type="application/ld+json"]').text)
             .fetch("@graph").find { |node| node["@id"] == "#{url}#content" }
  check(entry.at_css("lastmod")&.text == page["dateModified"], "#{url}: sitemap/schema modification mismatch")
end
check(File.read("#{BUILD}/robots.txt").include?("Sitemap: #{origin}/sitemap.xml"), "robots sitemap missing")
check(!File.read("#{BUILD}/robots.txt").match?(/^Disallow:\s*\/\s*$/i), "robots blocks the site")
puts "PASS: #{canonicals.size} content pages, #{notes.size} notes, #{redirects} redirects, #{link_count} local links/assets."
puts "PASS: titles, descriptions, canonical/social metadata, schema identities, authors, dates, headings and sitemap."
puts "REVIEW (not hard limits): titles over 60 characters: #{long_titles.inspect}"
puts "REVIEW (not hard limits): descriptions over 160 characters: #{long_descriptions.inspect}"
