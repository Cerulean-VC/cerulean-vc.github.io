# frozen_string_literal: true

# Automated verification suite for Substack -> Writing sync (spec tests 1–18, plus the
# missing-secret check and the dispatch-sync.rb handoff).
# Run from the site root:
#   bundle exec ruby scripts/test-sync-substack.rb

require "date"
require "fileutils"
require "json"
require "nokogiri"
require "open3"
require "stringio"
require "tmpdir"
require "yaml"

require_relative "sync-substack"

SITE_ROOT = File.expand_path("..", __dir__)

def assert(condition, message)
  raise "ASSERTION FAILED: #{message}" unless condition
end

def assert_eq(expected, actual, message)
  return if expected == actual

  raise "ASSERTION FAILED: #{message}\n  expected: #{expected.inspect}\n  actual:   #{actual.inspect}"
end

def build_rss(items)
  body = items.map do |item|
    <<~ITEM
      <item>
        <title><![CDATA[#{item.fetch(:title)}]]></title>
        <link>#{CGI.escapeHTML(item.fetch(:url))}</link>
        <pubDate>#{CGI.escapeHTML(item.fetch(:pub_date))}</pubDate>
        <description><![CDATA[#{item[:dek]}]]></description>
      </item>
    ITEM
  end.join("\n")

  <<~XML
    <?xml version="1.0" encoding="UTF-8"?>
    <rss version="2.0">
      <channel>
        <title>Cerulean Ventures</title>
        <link>https://ceruleanventures.substack.com</link>
        #{body}
      </channel>
    </rss>
  XML
end

def setup_fixture(dir, skip_urls: [], cutoff_date: "2026-12-21T18:32:28Z")
  FileUtils.mkdir_p(File.join(dir, "_data"))
  FileUtils.mkdir_p(File.join(dir, "scripts"))

  writing_yml = <<~YAML
    # Essays on Substack, newest first.
    # sectors: ids from sectors.yml. The home page shows the newest essay for each sector.

    - title: "Where Do You Put the Robot?"
      url: https://ceruleanventures.substack.com/p/where-do-you-put-the-robot
      date: 2026-12-21
      dek: "Why I’m betting on open source to beat the big AI labs in the physical economy, and how a race to the bottom can still produce some very large companies."
      sectors: [energy]

    # Preserved mid-file comment
    - title: "Who Washes the Funnel?"
      url: https://ceruleanventures.substack.com/p/who-washes-the-funnel
      date: 2026-12-07
      dek: "How cheaper comparisons could change what scientists buy and what drug manufacturers pay software companies to do."
      sectors: [manufacturing]
  YAML

  writing_html = File.read(File.join(SITE_ROOT, "writing.html"), encoding: "UTF-8")
  config_yml = {
    "feed_url" => "https://ceruleanventures.substack.com/feed",
    "allowed_host" => "ceruleanventures.substack.com",
    "cutoff_date" => cutoff_date,
    "max_dek_length" => 200,
    "skip_urls" => skip_urls
  }.to_yaml

  File.write(File.join(dir, "_data", "writing.yml"), writing_yml, encoding: "UTF-8")
  File.write(File.join(dir, "writing.html"), writing_html, encoding: "UTF-8")
  File.write(File.join(dir, "scripts", "substack-sync.yml"), config_yml, encoding: "UTF-8")
  writing_yml
end

def copy_full_site(dest)
  %w[
    _config.yml _data _includes _layouts _notes assets articles
    404.html CNAME Gemfile founders.html important-disclosures.md
    index.html investors.html portfolio.html team.html thesis.md
    website-terms-of-use.md writing.html scripts
  ].each do |entry|
    src = File.join(SITE_ROOT, entry)
    next unless File.exist?(src)

    FileUtils.cp_r(src, File.join(dest, entry))
  end
end

def run_cmd(cmd, chdir:, env: {})
  stdout, stderr, status = Open3.capture3(env, *cmd, chdir: chdir)
  [stdout, stderr, status]
end

tests = []
def test(num, name, &block)
  @tests ||= []
  @tests << [num, name, block]
end

# --- Selection tests (1-7) ---

test(1, "One new post: exactly one entry added at the top") do
  Dir.mktmpdir do |dir|
    setup_fixture(dir)
    rss = build_rss([
      {
        title: "Who Keeps the Sensors in the Water?",
        url: "https://ceruleanventures.substack.com/p/who-keeps-the-sensors-in-the-water",
        pub_date: "Tue, 29 Dec 2026 15:00:00 GMT",
        dek: "What happens to ocean observation when the grant ends."
      },
      {
        title: "Where Do You Put the Robot?",
        url: "https://ceruleanventures.substack.com/p/where-do-you-put-the-robot",
        pub_date: "Mon, 21 Dec 2026 18:32:28 GMT",
        dek: "Existing essay"
      }
    ])
    out = StringIO.new
    err = StringIO.new
    res = SubstackSync.sync(root: dir, feed_xml: rss, today: Date.new(2026, 12, 31), out: out, err: err)
    assert_eq(1, res[:added_count], "added_count")
    items = YAML.safe_load(File.read(File.join(dir, "_data", "writing.yml")), permitted_classes: [Date, Time])
    assert_eq(3, items.size, "total entries")
    assert_eq("Who Keeps the Sensors in the Water?", items.first["title"], "top entry title")
    assert_eq("2026-12-29", items.first["date"].to_s, "top entry date")
    assert_eq([], items.first["sectors"], "new entry has no automatic sector")
    html = File.read(File.join(dir, "writing.html"), encoding: "UTF-8")
    assert(html.include?("last_modified_at: 2026-12-31"), "writing.html last_modified_at updated")
  end
end

test(2, "Three new posts: all added newest first even when feed is unsorted") do
  Dir.mktmpdir do |dir|
    setup_fixture(dir)
    rss = build_rss([
      { title: "Second", url: "https://ceruleanventures.substack.com/p/second", pub_date: "Wed, 06 Jan 2027 14:00:00 GMT", dek: "Two" },
      { title: "Third", url: "https://ceruleanventures.substack.com/p/third", pub_date: "Wed, 27 Jan 2027 14:00:00 GMT", dek: "Three" },
      { title: "First", url: "https://ceruleanventures.substack.com/p/first", pub_date: "Tue, 29 Dec 2026 14:00:00 GMT", dek: "One" }
    ])
    res = SubstackSync.sync(root: dir, feed_xml: rss, today: Date.new(2027, 1, 28), out: StringIO.new, err: StringIO.new)
    assert_eq(3, res[:added_count], "added_count")
    items = YAML.safe_load(File.read(File.join(dir, "_data", "writing.yml")), permitted_classes: [Date, Time])
    assert_eq(%w[Third Second First], items[0, 3].map { |i| i["title"] }, "newest-first ordering")
  end
end

test(3, "No new posts: no file change") do
  Dir.mktmpdir do |dir|
    orig_yml = setup_fixture(dir)
    orig_html = File.read(File.join(dir, "writing.html"), encoding: "UTF-8")
    rss = build_rss([
      { title: "Where Do You Put the Robot?", url: "https://ceruleanventures.substack.com/p/where-do-you-put-the-robot", pub_date: "Mon, 21 Dec 2026 18:32:28 GMT", dek: "Same" }
    ])
    res = SubstackSync.sync(root: dir, feed_xml: rss, today: Date.new(2026, 12, 31), out: StringIO.new, err: StringIO.new)
    assert_eq(0, res[:added_count], "added_count")
    assert_eq(orig_yml, File.read(File.join(dir, "_data", "writing.yml"), encoding: "UTF-8"), "writing.yml untouched")
    assert_eq(orig_html, File.read(File.join(dir, "writing.html"), encoding: "UTF-8"), "writing.html untouched")
  end
end

test(4, "Same run twice: idempotent, no duplicate") do
  Dir.mktmpdir do |dir|
    setup_fixture(dir)
    rss = build_rss([
      { title: "Who Wrote the Physics?", url: "https://ceruleanventures.substack.com/p/who-wrote-the-physics", pub_date: "Wed, 06 Jan 2027 16:00:00 GMT", dek: "Dynamic models." }
    ])
    res1 = SubstackSync.sync(root: dir, feed_xml: rss, today: Date.new(2027, 1, 7), out: StringIO.new, err: StringIO.new)
    after_first = File.read(File.join(dir, "_data", "writing.yml"), encoding: "UTF-8")
    res2 = SubstackSync.sync(root: dir, feed_xml: rss, today: Date.new(2027, 1, 14), out: StringIO.new, err: StringIO.new)
    assert_eq(1, res1[:added_count], "first run adds 1")
    assert_eq(0, res2[:added_count], "second run adds 0")
    assert_eq(after_first, File.read(File.join(dir, "_data", "writing.yml"), encoding: "UTF-8"), "second run leaves file byte-identical")
  end
end

test(5, "Tracking params and trailing slash recognized as existing post") do
  Dir.mktmpdir do |dir|
    setup_fixture(dir, cutoff_date: "2026-12-01T00:00:00Z")
    rss = build_rss([
      {
        title: "Where Do You Put the Robot?",
        url: "https://ceruleanventures.substack.com/p/where-do-you-put-the-robot/?utm_source=substack&utm_medium=email#top",
        pub_date: "Mon, 21 Dec 2026 18:32:28 GMT",
        dek: "Duplicate with tracking params"
      },
      {
        title: "Fresh Post",
        url: "https://ceruleanventures.substack.com/p/fresh-post/?r=abc123",
        pub_date: "Tue, 29 Dec 2026 10:00:00 GMT",
        dek: "Stored without tracking params"
      }
    ])
    res = SubstackSync.sync(root: dir, feed_xml: rss, today: Date.new(2026, 12, 31), out: StringIO.new, err: StringIO.new)
    assert_eq(1, res[:added_count], "only fresh post added")
    assert_eq("https://ceruleanventures.substack.com/p/fresh-post", res[:added].first[:url], "canonical URL stripped query & trailing slash")
  end
end

test(6, "Web3 essays and anything at or before cutoff are ignored") do
  Dir.mktmpdir do |dir|
    setup_fixture(dir)
    rss = build_rss([
      { title: "The Technology of Trust in Web3 Investing", url: "https://ceruleanventures.substack.com/p/the-technology-of-trust-in-web3-investing", pub_date: "Tue, 20 Jun 2023 15:00:00 GMT", dek: "Old web3" },
      { title: "The Next Internet and Climate Tech Investing", url: "https://ceruleanventures.substack.com/p/the-next-internet-and-climate-tech", pub_date: "Tue, 13 Jun 2023 15:00:00 GMT", dek: "Old web3" },
      { title: "Exact Cutoff Instant", url: "https://ceruleanventures.substack.com/p/exact-cutoff", pub_date: "Mon, 21 Dec 2026 18:32:28 GMT", dek: "At cutoff" }
    ])
    res = SubstackSync.sync(root: dir, feed_xml: rss, today: Date.new(2026, 12, 31), out: StringIO.new, err: StringIO.new)
    assert_eq(0, res[:added_count], "all pre/at-cutoff items ignored")
  end
end

test(7, "Post on skip list is ignored even with tracking query") do
  Dir.mktmpdir do |dir|
    setup_fixture(dir, skip_urls: ["https://ceruleanventures.substack.com/p/removed-post/"])
    rss = build_rss([
      { title: "Removed Post", url: "https://ceruleanventures.substack.com/p/removed-post?utm_source=feed", pub_date: "Tue, 29 Dec 2026 12:00:00 GMT", dek: "Should stay off" }
    ])
    res = SubstackSync.sync(root: dir, feed_xml: rss, today: Date.new(2026, 12, 31), out: StringIO.new, err: StringIO.new)
    assert_eq(0, res[:added_count], "skipped post ignored")
  end
end

# --- Content tests (8-12) ---

test(8, "Quotes, colons, emoji and ampersand in title render safely in YAML and HTML") do
  Dir.mktmpdir do |dir|
    copy_full_site(dir)
    tricky_title = %q(Q&A: "AI" & 'Open Source' 🚀 — Part 6)
    rss = build_rss([
      { title: "Q&amp;A: &quot;AI&quot; &amp; &#39;Open Source&#39; 🚀 — Part 6", url: "https://ceruleanventures.substack.com/p/tricky-title", pub_date: "Tue, 29 Dec 2026 12:00:00 GMT", dek: "Clean subtitle with &#8217; quote &amp; colon: ok." }
    ])
    res = SubstackSync.sync(root: dir, feed_xml: rss, today: Date.new(2026, 12, 31), out: StringIO.new, err: StringIO.new)
    assert_eq(1, res[:added_count], "added 1")
    assert_eq(tricky_title, res[:added].first[:title], "decoded title")

    _out, err, status = run_cmd(%w[bundle exec jekyll build --strict_front_matter], chdir: dir, env: { "JEKYLL_ENV" => "production" })
    assert(status.success?, "jekyll build succeeded: #{err}")
    _out, err, status = run_cmd(%w[bundle exec ruby scripts/audit-seo.rb], chdir: dir)
    assert(status.success?, "audit-seo passed: #{err}")

    doc = Nokogiri::HTML(File.read(File.join(dir, "_site", "writing", "index.html"), encoding: "UTF-8"))
    link = doc.at_css('a[href="https://ceruleanventures.substack.com/p/tricky-title"]')
    assert(link, "link rendered")
    assert_eq(tricky_title, link.text, "title displayed accurately in HTML")
  end
end

test(9, "HTML or code in subtitle renders as plain text, never executed") do
  Dir.mktmpdir do |dir|
    copy_full_site(dir)
    raw_dek = '<script>alert("xss")</script> & <img src=x onerror=alert(1)>'
    rss = build_rss([
      { title: "Escaped Subtitle Check", url: "https://ceruleanventures.substack.com/p/escaped-subtitle", pub_date: "Tue, 29 Dec 2026 12:00:00 GMT", dek: raw_dek }
    ])
    res = SubstackSync.sync(root: dir, feed_xml: rss, today: Date.new(2026, 12, 31), out: StringIO.new, err: StringIO.new)
    assert_eq(1, res[:added_count], "added 1")

    _out, err, status = run_cmd(%w[bundle exec jekyll build --strict_front_matter], chdir: dir, env: { "JEKYLL_ENV" => "production" })
    assert(status.success?, "jekyll build succeeded: #{err}")
    _out, err, status = run_cmd(%w[bundle exec ruby scripts/audit-seo.rb], chdir: dir)
    assert(status.success?, "audit-seo passed: #{err}")

    doc = Nokogiri::HTML(File.read(File.join(dir, "_site", "writing", "index.html"), encoding: "UTF-8"))
    entry = doc.at_css('a[href="https://ceruleanventures.substack.com/p/escaped-subtitle"]').ancestors(".entry").first
    assert_eq(0, entry.css("script").size, "no script element inside entry")
    assert_eq(0, entry.css("img").size, "no img element inside entry")
    assert_eq(raw_dek, entry.at_css("p").text, "subtitle displayed literally as plain text")
  end
end

test(10, "Missing or overlong (>200 chars) subtitle left blank") do
  Dir.mktmpdir do |dir|
    setup_fixture(dir)
    long_dek = "A" * 201
    exact_dek = "B" * 200
    rss = build_rss([
      { title: "Missing Dek", url: "https://ceruleanventures.substack.com/p/missing-dek", pub_date: "Thu, 31 Dec 2026 12:00:00 GMT", dek: "   " },
      { title: "Overlong Dek", url: "https://ceruleanventures.substack.com/p/overlong-dek", pub_date: "Wed, 30 Dec 2026 12:00:00 GMT", dek: long_dek },
      { title: "Exact 200 Dek", url: "https://ceruleanventures.substack.com/p/exact-200-dek", pub_date: "Tue, 29 Dec 2026 12:00:00 GMT", dek: exact_dek }
    ])
    res = SubstackSync.sync(root: dir, feed_xml: rss, today: Date.new(2026, 12, 31), out: StringIO.new, err: StringIO.new)
    assert_eq(3, res[:added_count], "added 3")
    items = YAML.safe_load(File.read(File.join(dir, "_data", "writing.yml")), permitted_classes: [Date, Time])
    assert_eq(nil, items[0]["dek"], "missing dek is nil")
    assert_eq(nil, items[1]["dek"], "201-char dek is nil")
    assert_eq(exact_dek, items[2]["dek"], "200-char dek preserved")
  end
end

test(11, "Post published near midnight uses UTC date") do
  Dir.mktmpdir do |dir|
    setup_fixture(dir)
    rss = build_rss([
      { title: "Late EST", url: "https://ceruleanventures.substack.com/p/late-est", pub_date: "Mon, 28 Dec 2026 23:30:00 -0500", dek: "UTC is Dec 29" },
      { title: "Early CET", url: "https://ceruleanventures.substack.com/p/early-cet", pub_date: "Tue, 29 Dec 2026 00:15:00 +0200", dek: "UTC is Dec 28" }
    ])
    res = SubstackSync.sync(root: dir, feed_xml: rss, today: Date.new(2026, 12, 31), out: StringIO.new, err: StringIO.new)
    by_title = res[:added].to_h { |e| [e[:title], e[:date]] }
    assert_eq("2026-12-29", by_title["Late EST"], "EST late night rolls to next UTC day")
    assert_eq("2026-12-28", by_title["Early CET"], "CET just after midnight rolls to prior UTC day")
  end
end

test(12, "Existing entries and comments preserved character for character") do
  Dir.mktmpdir do |dir|
    orig_yml = setup_fixture(dir)
    idx = orig_yml.index(/^- title:/m)
    orig_header = orig_yml[0...idx]
    orig_tail = orig_yml[idx..]

    rss = build_rss([
      { title: "Preserve Everything", url: "https://ceruleanventures.substack.com/p/preserve-everything", pub_date: "Tue, 29 Dec 2026 12:00:00 GMT", dek: "Checking byte preservation." }
    ])
    SubstackSync.sync(root: dir, feed_xml: rss, today: Date.new(2026, 12, 31), out: StringIO.new, err: StringIO.new)
    updated = File.read(File.join(dir, "_data", "writing.yml"), encoding: "UTF-8")
    assert(updated.start_with?(orig_header), "header comments identical byte-for-byte")
    assert(updated.end_with?(orig_tail), "all existing entries and mid-file comments identical byte-for-byte")
  end
end

# --- Safety tests (13-18) ---

test(13, "Restricted name in any capitalization: post held, alert raised, name absent from logs") do
  Dir.mktmpdir do |dir|
    orig_yml = setup_fixture(dir)
    secret_name = "RedactedPharmaExample"
    rss = build_rss([
      { title: "Case study with #{secret_name.upcase}", url: "https://ceruleanventures.substack.com/p/case-#{secret_name.downcase}", pub_date: "Tue, 29 Dec 2026 12:00:00 GMT", dek: "Subtitle mentioning #{secret_name}" }
    ])
    out = StringIO.new
    err = StringIO.new
    res = SubstackSync.sync(root: dir, feed_xml: rss, restricted_terms: [secret_name], today: Date.new(2026, 12, 31), out: out, err: err)
    assert_eq(0, res[:added_count], "held post not added")
    assert_eq(1, res[:held_count], "held_count is 1")
    assert_eq(orig_yml, File.read(File.join(dir, "_data", "writing.yml"), encoding: "UTF-8"), "writing.yml unchanged")
    combined_logs = out.string + err.string
    assert(combined_logs.include?("HOLD:"), "alert message emitted")
    assert(!combined_logs.downcase.include?(secret_name.downcase), "restricted name must not appear in logs")

    # Verify CLI exits with code 2 (hold alert) and still hides the secret term.
    feed_path = File.join(dir, "feed.xml")
    summary_path = File.join(dir, "summary.json")
    File.write(feed_path, rss, encoding: "UTF-8")
    cli_out, cli_err, status = run_cmd(
      ["bundle", "exec", "ruby", File.join(SITE_ROOT, "scripts", "sync-substack.rb"), "--root", dir, "--feed-file", feed_path, "--summary-file", summary_path],
      chdir: SITE_ROOT,
      env: { "RESTRICTED_TERMS" => secret_name }
    )
    assert_eq(2, status.exitstatus, "CLI exits 2 on hold")
    assert(!(cli_out + cli_err + File.read(summary_path)).downcase.include?(secret_name.downcase), "CLI output and summary redact restricted name")
  end
end

test(14, "One held post and one clean post: only the clean one is written") do
  Dir.mktmpdir do |dir|
    setup_fixture(dir)
    secret_name = "RedactedPharmaExample"
    rss = build_rss([
      { title: "Clean Ocean Essay", url: "https://ceruleanventures.substack.com/p/clean-ocean-essay", pub_date: "Wed, 30 Dec 2026 12:00:00 GMT", dek: "All clear." },
      { title: "Held Essay", url: "https://ceruleanventures.substack.com/p/held-essay", pub_date: "Tue, 29 Dec 2026 12:00:00 GMT", dek: "Mentions #{secret_name.downcase} inside subtitle." }
    ])
    out = StringIO.new
    err = StringIO.new
    res = SubstackSync.sync(root: dir, feed_xml: rss, restricted_terms: [secret_name], today: Date.new(2026, 12, 31), out: out, err: err)
    assert_eq(1, res[:added_count], "clean post added")
    assert_eq(1, res[:held_count], "restricted post held")
    content = File.read(File.join(dir, "_data", "writing.yml"), encoding: "UTF-8")
    assert(content.include?("https://ceruleanventures.substack.com/p/clean-ocean-essay"), "clean post written")
    assert(!content.include?("held-essay"), "held post absent")
    assert(!(out.string + err.string).downcase.include?(secret_name.downcase), "restricted name absent from logs")
  end
end

test(15, "Feed down, blocked, empty or malformed: no change, error raised") do
  Dir.mktmpdir do |dir|
    orig_yml = setup_fixture(dir)
    bad_feeds = {
      empty: "",
      html_block: "<!DOCTYPE html><html><head><title>Just a moment...</title></head><body>Blocked</body></html>",
      malformed_xml: "<rss><channel><item><title>Unclosed",
      zero_items: '<?xml version="1.0"?><rss version="2.0"><channel><title>Empty</title></channel></rss>'
    }
    bad_feeds.each do |label, body|
      raised = false
      begin
        SubstackSync.sync(root: dir, feed_xml: body, today: Date.new(2026, 12, 31), out: StringIO.new, err: StringIO.new)
      rescue SubstackSync::FeedError
        raised = true
      end
      assert(raised, "expected FeedError for #{label}")
      assert_eq(orig_yml, File.read(File.join(dir, "_data", "writing.yml"), encoding: "UTF-8"), "writing.yml unchanged after #{label}")
    end

    # Also test refused off-host feed URL (simulating unreachable/invalid feed config)
    raised = false
    begin
      SubstackSync.fetch_feed("https://evil.example/feed", allowed_host: "ceruleanventures.substack.com")
    rescue SubstackSync::FeedError
      raised = true
    end
    assert(raised, "expected FeedError for off-host feed URL")
  end
end

test(16, "Link outside our Substack is rejected") do
  Dir.mktmpdir do |dir|
    orig_yml = setup_fixture(dir)
    rss = build_rss([
      { title: "External Post", url: "https://parul.substack.com/p/other-site", pub_date: "Tue, 29 Dec 2026 12:00:00 GMT", dek: "Wrong host" },
      { title: "Insecure Scheme", url: "http://ceruleanventures.substack.com/p/insecure", pub_date: "Tue, 29 Dec 2026 13:00:00 GMT", dek: "Not HTTPS" },
      { title: "JS Link", url: "javascript:alert(1)", pub_date: "Tue, 29 Dec 2026 14:00:00 GMT", dek: "Invalid scheme" }
    ])
    err = StringIO.new
    res = SubstackSync.sync(root: dir, feed_xml: rss, today: Date.new(2026, 12, 31), out: StringIO.new, err: err)
    assert_eq(0, res[:added_count], "zero external links added")
    assert_eq(3, res[:rejected_count], "all 3 rejected")
    assert_eq(orig_yml, File.read(File.join(dir, "_data", "writing.yml"), encoding: "UTF-8"), "writing.yml untouched")
  end
end

test(17, "Site build or audit failure prevents commit and push") do
  Dir.mktmpdir do |tmp|
    remote = File.join(tmp, "remote.git")
    work = File.join(tmp, "work")
    FileUtils.mkdir_p(work)
    copy_full_site(work)

    # Deliberately break SEO audit by duplicating a page title.
    thesis_path = File.join(work, "thesis.md")
    File.write(thesis_path, File.read(thesis_path).sub("seo_title: AI and Open-Source Investment Thesis", "seo_title: Investment Notes and Essays"))

    assert(run_cmd(["git", "init", "--bare", "-b", "main", remote], chdir: tmp).last.success?, "init bare remote")
    run_cmd(%w[git init -b main], chdir: work)
    run_cmd(%w[git config user.name Test], chdir: work)
    run_cmd(%w[git config user.email test@example.com], chdir: work)
    run_cmd(["git", "remote", "add", "origin", remote], chdir: work)
    run_cmd(%w[git add .], chdir: work)
    run_cmd(%w[git commit -m Initial], chdir: work)
    assert(run_cmd(%w[git push -u origin main], chdir: work).last.success?, "push initial")
    initial_sha = run_cmd(%w[git rev-parse HEAD], chdir: work).first.strip

    rss = build_rss([
      { title: "Blocked by Audit", url: "https://ceruleanventures.substack.com/p/blocked-by-audit", pub_date: "Tue, 29 Dec 2026 12:00:00 GMT", dek: "Should not push" }
    ])
    SubstackSync.sync(root: work, feed_xml: rss, today: Date.new(2026, 12, 31), out: StringIO.new, err: StringIO.new)

    _out, _err, status = run_cmd(%w[bash scripts/publish-sync.sh], chdir: work, env: { "JEKYLL_ENV" => "production" })
    assert(!status.success?, "publish-sync.sh must fail when audit-seo fails")

    remote_sha = run_cmd(["git", "--git-dir=#{remote}", "rev-parse", "refs/heads/main"], chdir: tmp).first.strip
    assert_eq(initial_sha, remote_sha, "remote main received zero commits")
  end
end

test(18, "Mid-run remote edit: unrelated edit preserved via rebase; conflicting edit aborts cleanly") do
  # 18a: Unrelated remote edit mid-run -> rebased cleanly and both edits preserved.
  Dir.mktmpdir do |tmp|
    remote = File.join(tmp, "remote.git")
    bot = File.join(tmp, "bot")
    human = File.join(tmp, "human")

    run_cmd(["git", "init", "--bare", "-b", "main", remote], chdir: tmp)
    FileUtils.mkdir_p(bot)
    setup_fixture(bot)
    File.write(File.join(bot, "_data", "team.yml"), "partners: [Jahed, Matthew]\n")
    FileUtils.cp(File.join(SITE_ROOT, "scripts", "publish-sync.sh"), File.join(bot, "scripts", "publish-sync.sh"))

    run_cmd(%w[git init -b main], chdir: bot)
    run_cmd(%w[git config user.name Bot], chdir: bot)
    run_cmd(%w[git config user.email bot@example.com], chdir: bot)
    run_cmd(["git", "remote", "add", "origin", remote], chdir: bot)
    run_cmd(%w[git add .], chdir: bot)
    run_cmd(%w[git commit -m Initial], chdir: bot)
    assert(run_cmd(%w[git push -u origin main], chdir: bot).last.success?, "initial push")

    # Human clones and pushes an unrelated Team update while bot is running.
    assert(run_cmd(["git", "clone", remote, human], chdir: tmp).last.success?, "clone human")
    run_cmd(%w[git config user.name Human], chdir: human)
    run_cmd(%w[git config user.email human@example.com], chdir: human)
    File.write(File.join(human, "_data", "team.yml"), "partners: [Jahed, Matthew]\nadvisors: [Updated]\n")
    run_cmd(%w[git add _data/team.yml], chdir: human)
    run_cmd(%w[git commit -m HumanEdit], chdir: human)
    assert(run_cmd(%w[git push origin main], chdir: human).last.success?, "human push")

    # Bot applies Substack sync on the earlier commit and publishes.
    rss = build_rss([
      { title: "Concurrent Safe Post", url: "https://ceruleanventures.substack.com/p/concurrent-safe", pub_date: "Tue, 29 Dec 2026 12:00:00 GMT", dek: "Rebase test" }
    ])
    SubstackSync.sync(root: bot, feed_xml: rss, today: Date.new(2026, 12, 31), out: StringIO.new, err: StringIO.new)

    _out, err, status = run_cmd(%w[bash scripts/publish-sync.sh], chdir: bot, env: { "VERIFY_CMD" => "true" })
    assert(status.success?, "publish-sync.sh rebased and pushed cleanly: #{err}")

    run_cmd(%w[git pull --ff-only origin main], chdir: human)
    assert(File.read(File.join(human, "_data", "team.yml")).include?("advisors: [Updated]"), "human edit preserved")
    assert(File.read(File.join(human, "_data", "writing.yml")).include?("concurrent-safe"), "bot sync preserved")
  end

  # 18b: Conflicting remote edit on _data/writing.yml -> aborted cleanly, human edit preserved.
  Dir.mktmpdir do |tmp|
    remote = File.join(tmp, "remote.git")
    bot = File.join(tmp, "bot")
    human = File.join(tmp, "human")

    run_cmd(["git", "init", "--bare", "-b", "main", remote], chdir: tmp)
    FileUtils.mkdir_p(bot)
    setup_fixture(bot)
    FileUtils.cp(File.join(SITE_ROOT, "scripts", "publish-sync.sh"), File.join(bot, "scripts", "publish-sync.sh"))

    run_cmd(%w[git init -b main], chdir: bot)
    run_cmd(%w[git config user.name Bot], chdir: bot)
    run_cmd(%w[git config user.email bot@example.com], chdir: bot)
    run_cmd(["git", "remote", "add", "origin", remote], chdir: bot)
    run_cmd(%w[git add .], chdir: bot)
    run_cmd(%w[git commit -m Initial], chdir: bot)
    run_cmd(%w[git push -u origin main], chdir: bot)

    run_cmd(["git", "clone", remote, human], chdir: tmp)
    run_cmd(%w[git config user.name Human], chdir: human)
    run_cmd(%w[git config user.email human@example.com], chdir: human)
    human_writing = File.read(File.join(human, "_data", "writing.yml")).sub(
      '- title: "Where Do You Put the Robot?"',
      "- title: \"Human Added Post\"\n  url: https://ceruleanventures.substack.com/p/human-post\n  date: 2026-12-29\n  dek: \"Human edit\"\n  sectors: [oceans]\n\n- title: \"Where Do You Put the Robot?\""
    )
    File.write(File.join(human, "_data", "writing.yml"), human_writing)
    run_cmd(%w[git add _data/writing.yml], chdir: human)
    run_cmd(%w[git commit -m HumanWritingEdit], chdir: human)
    run_cmd(%w[git push origin main], chdir: human)
    human_sha = run_cmd(%w[git rev-parse HEAD], chdir: human).first.strip

    rss = build_rss([
      { title: "Bot Conflicting Post", url: "https://ceruleanventures.substack.com/p/bot-post", pub_date: "Tue, 29 Dec 2026 12:00:00 GMT", dek: "Conflict test" }
    ])
    SubstackSync.sync(root: bot, feed_xml: rss, today: Date.new(2026, 12, 31), out: StringIO.new, err: StringIO.new)

    _out, err, status = run_cmd(%w[bash scripts/publish-sync.sh], chdir: bot, env: { "VERIFY_CMD" => "true" })
    assert(!status.success?, "publish-sync.sh must abort on conflict")
    assert(err.include?("CONFLICT:"), "conflict alert emitted")

    remote_sha = run_cmd(["git", "--git-dir=#{remote}", "rev-parse", "refs/heads/main"], chdir: tmp).first.strip
    assert_eq(human_sha, remote_sha, "human commit preserved untouched on remote")
    rebase_dir = File.join(bot, ".git", "rebase-merge")
    assert(!File.exist?(rebase_dir), "rebase cleanly aborted")
  end
end

test(19, "Missing or empty restricted-name secret: sync refuses to run") do
  Dir.mktmpdir do |dir|
    orig_yml = setup_fixture(dir)
    feed_path = File.join(dir, "feed.xml")
    File.write(feed_path, build_rss([
      { title: "Clean Post", url: "https://ceruleanventures.substack.com/p/clean-post", pub_date: "Tue, 29 Dec 2026 12:00:00 GMT", dek: "All clear." }
    ]), encoding: "UTF-8")
    cmd = ["bundle", "exec", "ruby", File.join(SITE_ROOT, "scripts", "sync-substack.rb"), "--root", dir, "--feed-file", feed_path]

    [nil, "", " ,\n; "].each do |value|
      [[], ["--dry-run"]].each do |flags|
        _out, err, status = run_cmd(cmd + flags, chdir: SITE_ROOT, env: { "RESTRICTED_TERMS" => value })
        assert_eq(1, status.exitstatus, "CLI exits 1 when secret is #{value.inspect}")
        assert(err.include?("RESTRICTED_TERMS is missing or empty"), "missing secret is explained")
        assert_eq(orig_yml, File.read(File.join(dir, "_data", "writing.yml"), encoding: "UTF-8"), "writing.yml unchanged")
      end
    end

    _out, err, status = run_cmd(cmd, chdir: SITE_ROOT, env: { "RESTRICTED_TERMS" => "RedactedPharmaExample" })
    assert(status.success?, "clean post syncs once the secret is present: #{err}")
  end
end

# --- Handoff tests (20-22) ---

HANDOFF_POST = {
  title: "Q&amp;A: Who Pays? 🚀", url: "https://ceruleanventures.substack.com/p/who-pays",
  pub_date: "Tue, 29 Dec 2026 12:00:00 GMT", dek: "Shows &amp;lt;b&amp;gt; literally."
}.freeze
HANDOFF_OLD_POST = {
  title: "Where Do You Put the Robot?", url: "https://ceruleanventures.substack.com/p/where-do-you-put-the-robot",
  pub_date: "Mon, 21 Dec 2026 18:32:28 GMT", dek: "Existing"
}.freeze

# Runs dispatch-sync.rb against a stand-in gh that serves the fixture and records the payload.
def run_dispatch(dir, posts, *flags, watch_exit: 0)
  bin = File.join(dir, "bin")
  FileUtils.mkdir_p(bin)
  File.write(File.join(bin, "gh"), <<~SH)
    #!/bin/sh
    case "$1 $2" in
      "workflow run") cat > "#{dir}/payload.json"; echo "https://github.com/Cerulean-VC/cerulean-vc.github.io/actions/runs/123" ;;
      "run watch") exit #{watch_exit} ;;
      api*) case "$*" in
        *substack-sync.yml*) cat "#{dir}/scripts/substack-sync.yml" ;;
        *writing.yml*) cat "#{dir}/_data/writing.yml" ;;
        *) exit 1 ;;
      esac ;;
      *) exit 1 ;;
    esac
  SH
  File.chmod(0o755, File.join(bin, "gh"))
  feed_path = File.join(dir, "feed.xml")
  File.write(feed_path, build_rss(posts), encoding: "UTF-8")
  FileUtils.rm_f(File.join(dir, "payload.json"))
  run_cmd(
    ["bundle", "exec", "ruby", File.join(SITE_ROOT, "scripts", "dispatch-sync.rb"), "--feed-file", feed_path, *flags],
    chdir: SITE_ROOT, env: { "PATH" => "#{bin}:#{ENV['PATH']}" }
  )
end

test(20, "Handoff: only new posts are sent, and the result matches reading the feed directly") do
  Dir.mktmpdir do |dir|
    setup_fixture(dir)
    _out, err, status = run_dispatch(dir, [HANDOFF_POST, HANDOFF_OLD_POST])
    assert(status.success?, "dispatch succeeded: #{err}")
    payload = JSON.parse(File.read(File.join(dir, "payload.json"), encoding: "UTF-8"))
    assert_eq("false", payload["dry_run"], "real run requested")
    items = SubstackSync.parse_items(payload["items_json"])
    assert_eq([HANDOFF_POST[:url]], items.map { |i| i[:raw_url] }, "only the new post is sent")

    quiet = { today: Date.new(2026, 12, 31), dry_run: true, out: StringIO.new, err: StringIO.new }
    direct = SubstackSync.sync(root: dir, feed_xml: build_rss([HANDOFF_POST]), **quiet)
    handed = SubstackSync.sync(root: dir, feed_items: items, **quiet)
    assert_eq(1, handed[:added_count], "post accepted")
    assert_eq(direct, handed, "same result either way")
  end
end

test(21, "Handoff: quiet with nothing new, previews on request, fails when the GitHub run fails") do
  Dir.mktmpdir do |dir|
    setup_fixture(dir)
    payload_path = File.join(dir, "payload.json")

    _out, _err, status = run_dispatch(dir, [HANDOFF_OLD_POST])
    assert(status.success?, "nothing new is a success")
    assert(!File.exist?(payload_path), "no workflow started")

    _out, _err, status = run_dispatch(dir, [HANDOFF_OLD_POST], "--dry-run")
    assert(status.success?, "preview succeeds")
    assert_eq({ "items_json" => "[]", "dry_run" => "true" }, JSON.parse(File.read(payload_path)), "empty preview sent")

    _out, err, status = run_dispatch(dir, [HANDOFF_POST], watch_exit: 1)
    assert_eq(1, status.exitstatus, "failed run is reported")
    assert(err.include?("actions/runs/123"), "failure links to the run")
  end
end

test(22, "Handoff items get every safety check, and malformed items change nothing") do
  Dir.mktmpdir do |dir|
    orig_yml = setup_fixture(dir)
    items_path = File.join(dir, "items.json")
    cmd = ["bundle", "exec", "ruby", File.join(SITE_ROOT, "scripts", "sync-substack.rb"), "--root", dir, "--items-file", items_path]
    env = { "RESTRICTED_TERMS" => "RedactedPharmaExample" }
    item = { raw_title: "Post", raw_url: HANDOFF_POST[:url], raw_date: HANDOFF_POST[:pub_date], raw_dek: "" }

    cases = {
      JSON.generate([item.merge(raw_dek: "redactedpharmaexample")]) => 2,
      JSON.generate([item.merge(raw_url: "https://evil.example/p/x")]) => 2,
      JSON.generate([item.merge(raw_date: "not a date")]) => 2,
      "not json" => 1,
      "{}" => 1,
      '["x"]' => 1,
      "" => 1,
      "[]" => 0
    }
    cases.each do |body, code|
      File.write(items_path, body, encoding: "UTF-8")
      out, err, status = run_cmd(cmd, chdir: SITE_ROOT, env: env)
      assert_eq(code, status.exitstatus, "exit code for #{body.inspect}")
      assert(!(out + err).downcase.include?("redactedpharmaexample"), "restricted name absent from logs")
      assert_eq(orig_yml, File.read(File.join(dir, "_data", "writing.yml"), encoding: "UTF-8"), "writing.yml unchanged")
    end
  end
end

passed = 0
@tests.each do |num, name, block|
  block.call
  puts "PASS [#{num}/#{@tests.size}]: #{name}"
  passed += 1
end

puts "\nALL #{passed}/#{@tests.size} SUBSTACK SYNC TESTS PASSED."
