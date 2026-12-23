# frozen_string_literal: true

# Substack blocks GitHub's servers, so this reads the feed from a machine it accepts and
# hands any new posts to the "Sync Substack to Writing" workflow, which checks and publishes them.
# Run from the site root (needs an authenticated gh):
#   ruby scripts/dispatch-sync.rb [--dry-run] [--feed-file path]
# --dry-run always starts a preview run on GitHub, even with nothing new to send.

require "open3"

require_relative "sync-substack"

module SubstackDispatch
  REPO = "Cerulean-VC/cerulean-vc.github.io"
  WORKFLOW = "sync-substack.yml"
  # GitHub caps the whole workflow_dispatch payload at 65,535 characters.
  MAX_PAYLOAD_CHARS = 60_000

  module_function

  def gh(*args, stdin: "")
    out, err, status = Open3.capture3("gh", *args, stdin_data: stdin)
    raise SubstackSync::Error, "gh #{args.first(2).join(' ')} failed: #{err.strip}" unless status.success?

    out.force_encoding("UTF-8")
  end

  # Read main from GitHub so an outdated local clone can't resend or miss posts.
  def published_file(path)
    gh("api", "-H", "Accept: application/vnd.github.raw+json", "repos/#{REPO}/contents/#{path}?ref=main")
  end

  def run(dry_run:, feed_xml: nil)
    config = SubstackSync.parse_config(published_file("scripts/substack-sync.yml"))
    feed_xml ||= SubstackSync.fetch_feed(config[:feed_url], allowed_host: config[:allowed_host])
    items = SubstackSync.pending_items(
      SubstackSync.parse_feed(feed_xml),
      config: config,
      existing_raw: published_file("_data/writing.yml")
    )

    if items.empty? && !dry_run
      puts "No new Substack posts to send."
      return
    end

    payload = JSON.generate("items_json" => JSON.generate(items), "dry_run" => dry_run.to_s)
    raise SubstackSync::Error, "Feed items are too large to send to GitHub" if payload.length > MAX_PAYLOAD_CHARS

    run_url = gh("workflow", "run", WORKFLOW, "--repo", REPO, "--ref", "main", "--json", stdin: payload)[%r{https://\S+/actions/runs/\d+}]
    raise SubstackSync::Error, "Workflow started, but gh did not return its run URL" unless run_url

    puts "Sent #{items.size} item(s) to GitHub#{' (dry run)' if dry_run}: #{run_url}"
    begin
      gh("run", "watch", run_url[/\d+\z/], "--repo", REPO, "--exit-status", "--interval", "10")
    rescue SubstackSync::Error
      raise SubstackSync::Error, "Workflow run did not succeed: #{run_url}"
    end
    puts "Workflow run succeeded."
  end
end

if __FILE__ == $PROGRAM_NAME
  options = { dry_run: false, feed_file: nil }
  OptionParser.new do |opts|
    opts.banner = "Usage: ruby scripts/dispatch-sync.rb [options]"
    opts.on("--dry-run", "Start a preview run that publishes nothing") { options[:dry_run] = true }
    opts.on("--feed-file FILE", "Read RSS XML from a local file instead of fetching") { |v| options[:feed_file] = File.expand_path(v) }
  end.parse!

  begin
    feed_xml = options[:feed_file] ? File.read(options[:feed_file], encoding: "UTF-8") : nil
    SubstackDispatch.run(dry_run: options[:dry_run], feed_xml: feed_xml)
  rescue SubstackSync::Error => e
    warn "ERROR: #{e.message}"
    exit(1)
  end
end
