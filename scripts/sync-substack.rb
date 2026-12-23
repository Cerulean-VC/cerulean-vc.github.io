# frozen_string_literal: true

# Sync new public Substack posts into _data/writing.yml and writing.html.
# Run from the site root:
#   bundle exec ruby scripts/sync-substack.rb [--dry-run] [--feed-file path] [--summary-file path]

require "cgi"
require "date"
require "json"
require "net/http"
require "nokogiri"
require "optparse"
require "set"
require "time"
require "uri"
require "yaml"

module SubstackSync
  class Error < StandardError; end
  class FeedError < Error; end

  MAX_REDIRECTS = 3
  OPEN_TIMEOUT = 15
  READ_TIMEOUT = 20
  USER_AGENT = "cerulean-vc-writing-sync/1.0 (+https://cerulean.vc/writing/)"

  module_function

  def parse_config(text)
    raw = YAML.safe_load(text, permitted_classes: [Date, Time])
    raise Error, "Invalid sync config" unless raw.is_a?(Hash)

    {
      feed_url: raw.fetch("feed_url").to_s.strip,
      allowed_host: raw.fetch("allowed_host").to_s.strip.downcase,
      cutoff_time: Time.iso8601(raw.fetch("cutoff_date").to_s).utc,
      max_dek_length: Integer(raw.fetch("max_dek_length", 200)),
      skip_urls: Array(raw["skip_urls"]).map(&:to_s).reject(&:empty?)
    }
  end

  def parse_restricted_terms(raw)
    return [] if raw.nil? || raw.to_s.strip.empty?

    raw.to_s.split(/[\r\n,;]+/).map(&:strip).reject(&:empty?).uniq(&:downcase)
  end

  def compile_restricted_patterns(terms)
    terms.map do |term|
      escaped = Regexp.escape(term)
      prefix = term.match?(/\A[A-Za-z0-9]/) ? "(?<![A-Za-z0-9])" : ""
      suffix = term.match?(/[A-Za-z0-9]\z/) ? "(?![A-Za-z0-9])" : ""
      Regexp.new("#{prefix}#{escaped}#{suffix}", Regexp::IGNORECASE)
    end
  end

  def matches_restricted?(patterns, *fields)
    return false if patterns.empty?

    haystack = fields.compact.join("\n")
    patterns.any? { |pattern| pattern.match?(haystack) }
  end

  def normalize_url(raw_url, allowed_host:)
    text = raw_url.to_s.strip
    return nil if text.empty?

    uri = URI.parse(text)
    return nil unless uri.is_a?(URI::HTTP) && uri.scheme == "https"
    return nil if uri.host.nil? || uri.host.downcase != allowed_host.downcase
    return nil if !uri.userinfo.nil? || (!uri.port.nil? && uri.port != 443)

    path = uri.path.to_s.sub(%r{/+\z}, "")
    return nil if path.empty?

    "https://#{uri.host.downcase}#{path}"
  rescue URI::InvalidURIError
    nil
  end

  def clean_text(raw)
    return "" if raw.nil?

    decoded = CGI.unescapeHTML(raw.to_s)
    decoded.gsub(/[\x00-\x08\x0B\x0C\x0E-\x1F\x7F]/, "")
           .gsub(/\s+/, " ")
           .strip
  end

  def parse_pub_date(raw)
    text = raw.to_s.strip
    return nil if text.empty?

    begin
      Time.rfc2822(text).utc
    rescue ArgumentError
      Time.iso8601(text).utc
    end
  rescue ArgumentError
    nil
  end

  def fetch_feed(url, allowed_host:, max_redirects: MAX_REDIRECTS)
    current = url
    redirects = 0

    loop do
      uri = URI.parse(current)
      unless uri.is_a?(URI::HTTPS) && uri.host&.downcase == allowed_host.downcase
        raise FeedError, "Refused to fetch feed outside https://#{allowed_host}"
      end

      response = Net::HTTP.start(
        uri.host,
        uri.port,
        use_ssl: true,
        open_timeout: OPEN_TIMEOUT,
        read_timeout: READ_TIMEOUT
      ) do |http|
        request = Net::HTTP::Get.new(uri)
        request["User-Agent"] = USER_AGENT
        request["Accept"] = "application/rss+xml, application/xml, text/xml;q=0.9"
        http.request(request)
      end

      case response
      when Net::HTTPSuccess
        body = response.body.to_s
        raise FeedError, "Feed returned an empty response body" if body.strip.empty?

        return body
      when Net::HTTPRedirection
        redirects += 1
        raise FeedError, "Too many redirects fetching feed" if redirects > max_redirects

        location = response["location"].to_s.strip
        raise FeedError, "Redirect missing Location header" if location.empty?

        current = URI.join(uri, location).to_s
      else
        raise FeedError, "Feed request failed with HTTP #{response.code}"
      end
    end
  rescue SocketError, Timeout::Error, Errno::ECONNREFUSED, Errno::ECONNRESET,
         Errno::EHOSTUNREACH, OpenSSL::SSL::SSLError, IOError, URI::InvalidURIError => e
    raise FeedError, "Feed request failed: #{e.class}: #{e.message}"
  end

  def parse_feed(xml_text)
    raise FeedError, "Feed body is empty" if xml_text.nil? || xml_text.strip.empty?

    doc = Nokogiri::XML(xml_text) { |cfg| cfg.strict.nonet }
    channel = doc.at_xpath("/rss/channel")
    raise FeedError, "Feed is not a valid RSS channel document" unless channel

    item_nodes = channel.xpath("item")
    raise FeedError, "Feed contained zero items" if item_nodes.empty?

    item_nodes.map do |node|
      {
        raw_title: node.at_xpath("title")&.text.to_s,
        raw_url: node.at_xpath("link")&.text.to_s.strip,
        raw_date: node.at_xpath("pubDate")&.text.to_s.strip,
        raw_dek: node.at_xpath("description")&.text.to_s
      }
    end
  rescue Nokogiri::XML::SyntaxError => e
    raise FeedError, "Malformed feed XML: #{e.message}"
  end

  # Items sent by scripts/dispatch-sync.rb: a JSON list of parse_feed hashes.
  def parse_items(json_text)
    items = JSON.parse(json_text)
    raise FeedError, "Items must be a JSON list of objects" unless items.is_a?(Array) && items.all? { |i| i.is_a?(Hash) }

    items.map do |item|
      %w[raw_title raw_url raw_date raw_dek].map { |key| [key.to_sym, item[key].to_s] }.to_h
    end
  rescue JSON::ParserError
    raise FeedError, "Items are not valid JSON"
  end

  def existing_url_set(items, allowed_host:)
    items.map { |item| item.is_a?(Hash) && item["url"] ? normalize_url(item["url"], allowed_host: allowed_host) : nil }
         .compact.to_set
  end

  def skip_url_set(config)
    config[:skip_urls].map do |raw_skip|
      normalize_url(raw_skip, allowed_host: config[:allowed_host]) ||
        raise(Error, "Invalid skip_urls entry in config: #{raw_skip}")
    end.to_set
  end

  # Items the site doesn't have yet. Invalid ones are kept so the sync can reject them visibly.
  def pending_items(feed_items, config:, existing_raw:)
    existing = YAML.safe_load(existing_raw, permitted_classes: [Date, Time])
    raise Error, "_data/writing.yml must be a YAML list" unless existing.is_a?(Array)

    known = existing_url_set(existing, allowed_host: config[:allowed_host]) | skip_url_set(config)
    feed_items.reject do |item|
      published_at = parse_pub_date(item[:raw_date])
      (published_at && published_at <= config[:cutoff_time]) ||
        known.include?(normalize_url(item[:raw_url], allowed_host: config[:allowed_host]))
    end
  end

  def format_entry(entry)
    lines = [
      "- title: #{JSON.generate(entry.fetch(:title))}",
      "  url: #{entry.fetch(:url)}",
      "  date: #{entry.fetch(:date)}"
    ]
    dek = entry[:dek]
    lines << (dek && !dek.empty? ? "  dek: #{JSON.generate(dek)}" : "  dek:")
    lines << "  sectors: []"
    lines.join("\n")
  end

  def splice_writing_yaml(existing_raw, new_entries)
    return existing_raw if new_entries.empty?

    block = new_entries.map { |entry| format_entry(entry) }.join("\n\n")
    idx = existing_raw.index(/^- title:/m)
    if idx
      prefix = existing_raw[0...idx]
      suffix = existing_raw[idx..]
      prefix + block + "\n\n" + suffix
    else
      base = existing_raw.rstrip
      base.empty? ? "#{block}\n" : "#{base}\n\n#{block}\n"
    end
  end

  def update_last_modified(html_text, date_str)
    parts = html_text.split(/\A---\s*\n(.*?)\n---\s*\n/m, 2)
    raise Error, "writing.html missing YAML front matter" unless parts.length == 3

    front_matter = parts[1]
    body = parts[2]
    unless front_matter.match?(/^last_modified_at:\s*\d{4}-\d{2}-\d{2}\s*$/)
      raise Error, "writing.html missing last_modified_at front matter field"
    end

    updated_fm = front_matter.sub(/^last_modified_at:\s*\d{4}-\d{2}-\d{2}\s*$/, "last_modified_at: #{date_str}")
    "---\n#{updated_fm}\n---\n#{body}"
  end

  def sync(
    root:,
    config_path: nil,
    feed_xml: nil,
    feed_items: nil,
    restricted_terms: nil,
    dry_run: false,
    today: Date.today,
    out: $stdout,
    err: $stderr
  )
    config_file = config_path || File.join(root, "scripts", "substack-sync.yml")
    writing_yml_path = File.join(root, "_data", "writing.yml")
    writing_html_path = File.join(root, "writing.html")

    config = parse_config(File.read(config_file, encoding: "UTF-8"))
    terms = restricted_terms.nil? ? parse_restricted_terms(ENV["RESTRICTED_TERMS"]) : Array(restricted_terms)
    patterns = compile_restricted_patterns(terms)

    existing_raw = File.read(writing_yml_path, encoding: "UTF-8")
    existing_items = YAML.safe_load(existing_raw, permitted_classes: [Date, Time]) || []
    raise Error, "_data/writing.yml must be a YAML list" unless existing_items.is_a?(Array)

    existing_urls = existing_url_set(existing_items, allowed_host: config[:allowed_host])
    skip_urls = skip_url_set(config)

    feed_items ||= parse_feed(feed_xml || fetch_feed(config[:feed_url], allowed_host: config[:allowed_host]))

    candidates = []
    held = []
    rejected = []
    seen_in_feed = Set.new

    feed_items.each do |item|
      published_at = parse_pub_date(item[:raw_date])
      unless published_at
        rejected << { reason: "invalid_pub_date" }
        err.puts "REJECT: 1 feed item had an unparseable publication date and was skipped."
        next
      end

      next if published_at <= config[:cutoff_time]

      url = normalize_url(item[:raw_url], allowed_host: config[:allowed_host])
      unless url
        rejected << { reason: "disallowed_url", date: published_at.strftime("%Y-%m-%d") }
        err.puts "REJECT: 1 feed item had a link outside https://#{config[:allowed_host]} (published #{published_at.strftime('%Y-%m-%d')} UTC) and was rejected."
        next
      end

      next if existing_urls.include?(url) || skip_urls.include?(url) || seen_in_feed.include?(url)

      seen_in_feed.add(url)

      title = clean_text(item[:raw_title])
      if title.empty?
        rejected << { reason: "empty_title", date: published_at.strftime("%Y-%m-%d") }
        err.puts "REJECT: 1 feed item had an empty title (published #{published_at.strftime('%Y-%m-%d')} UTC) and was rejected."
        next
      end

      dek = clean_text(item[:raw_dek])
      raw_dek_for_check = dek

      if matches_restricted?(patterns, title, raw_dek_for_check, url)
        held << { date: published_at.strftime("%Y-%m-%d") }
        err.puts "HOLD: 1 feed item matched disclosure policy and was withheld (published #{published_at.strftime('%Y-%m-%d')} UTC)."
        next
      end

      dek = nil if dek.empty? || dek.length > config[:max_dek_length]

      candidates << {
        title: title,
        url: url,
        date: published_at.strftime("%Y-%m-%d"),
        published_at: published_at,
        dek: dek
      }
    end

    new_entries = candidates.sort_by { |c| [-c[:published_at].to_f, c[:url]] }

    if new_entries.empty?
      out.puts(dry_run ? "DRY RUN: 0 new Substack posts to add." : "No new Substack posts to add.")
    elsif dry_run
      out.puts "DRY RUN: would add #{new_entries.size} post(s):"
      new_entries.each { |e| out.puts "  - #{e[:date]} | #{e[:title]} | #{e[:url]}" }
    else
      updated_yaml = splice_writing_yaml(existing_raw, new_entries)
      reparsed = YAML.safe_load(updated_yaml, permitted_classes: [Date, Time])
      unless reparsed.is_a?(Array) && reparsed.size == existing_items.size + new_entries.size
        raise Error, "Updated _data/writing.yml failed round-trip validation"
      end

      new_entries.each_with_index do |expected, i|
        actual = reparsed[i]
        unless actual["title"] == expected[:title] &&
               actual["url"] == expected[:url] &&
               actual["date"].to_s == expected[:date] &&
               (actual["dek"].to_s == expected[:dek].to_s) &&
               actual["sectors"] == []
          raise Error, "Updated _data/writing.yml entry #{i} did not round-trip accurately"
        end
      end

      writing_html_raw = File.read(writing_html_path, encoding: "UTF-8")
      updated_html = update_last_modified(writing_html_raw, today.strftime("%Y-%m-%d"))

      File.write(writing_yml_path, updated_yaml, encoding: "UTF-8")
      File.write(writing_html_path, updated_html, encoding: "UTF-8")

      out.puts "Added #{new_entries.size} post(s) to _data/writing.yml:"
      new_entries.each { |e| out.puts "  - #{e[:date]} | #{e[:title]} | #{e[:url]}" }
    end

    {
      added: new_entries.map { |e| e.reject { |k, _| k == :published_at } },
      added_count: new_entries.size,
      held_count: held.size,
      rejected_count: rejected.size,
      dry_run: dry_run
    }
  end
end

if __FILE__ == $PROGRAM_NAME
  options = {
    root: File.expand_path("..", __dir__),
    config_path: nil,
    feed_file: nil,
    items_file: nil,
    summary_file: nil,
    dry_run: false,
    today: Time.now.utc.to_date
  }

  OptionParser.new do |opts|
    opts.banner = "Usage: ruby scripts/sync-substack.rb [options]"
    opts.on("--root DIR", "Site root directory") { |v| options[:root] = File.expand_path(v) }
    opts.on("--config FILE", "Path to substack-sync.yml") { |v| options[:config_path] = File.expand_path(v) }
    opts.on("--feed-file FILE", "Read RSS XML from a local file instead of fetching") { |v| options[:feed_file] = File.expand_path(v) }
    opts.on("--items-file FILE", "Read items sent by dispatch-sync.rb instead of fetching") { |v| options[:items_file] = File.expand_path(v) }
    opts.on("--summary-file FILE", "Write JSON summary to FILE") { |v| options[:summary_file] = File.expand_path(v) }
    opts.on("--today YYYY-MM-DD", "Override UTC date for writing.html last_modified_at") { |v| options[:today] = Date.iso8601(v) }
    opts.on("--dry-run", "Preview additions without modifying files") { options[:dry_run] = true }
  end.parse!

  begin
    if SubstackSync.parse_restricted_terms(ENV["RESTRICTED_TERMS"]).empty?
      raise SubstackSync::Error, "RESTRICTED_TERMS is missing or empty; refusing to run without the disclosure check"
    end

    feed_xml = options[:feed_file] ? File.read(options[:feed_file], encoding: "UTF-8") : nil
    feed_items = options[:items_file] ? SubstackSync.parse_items(File.read(options[:items_file], encoding: "UTF-8")) : nil
    result = SubstackSync.sync(
      root: options[:root],
      config_path: options[:config_path],
      feed_xml: feed_xml,
      feed_items: feed_items,
      dry_run: options[:dry_run],
      today: options[:today]
    )

    if options[:summary_file]
      File.write(options[:summary_file], JSON.pretty_generate(result) + "\n", encoding: "UTF-8")
    end

    exit(2) if result[:held_count] > 0 || result[:rejected_count] > 0
    exit(0)
  rescue SubstackSync::Error => e
    warn "ERROR: #{e.message}"
    exit(1)
  end
end
