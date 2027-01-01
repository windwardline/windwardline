# frozen_string_literal: true

# Contact addresses in every repository's user-facing source (FLEET.md "Contact
# addresses"). CONTACT is the only executable copy of the approved map.
# tests/contact-addresses-test.rb holds the owner's table and fails if this map
# or FLEET.md's table differs from it. Only the owner changes the rule, by a pull
# request that says so.
#
#   contact_addresses.rb audit --snapshot-manifest FILE COUNT [HELD]
#     read every repo<TAB>commit row the conformance checker captured ("-" reads
#     stdin). HELD names the repositories whose missing contact is excused, from
#     FLEET.md's Held repos register. A hold never excuses a wrong address.
#
# Exit 0 conformant, 1 a repository breaks the rule, 2 incomplete.

require_relative "media_provenance"

module ContactAddresses
  Incomplete = MediaProvenance::Incomplete

  DOMAIN = "windwardline.com"
  # A repository absent from this map is a product and uses DEFAULT_CONTACT, so
  # one created tomorrow is covered without an edit here.
  CONTACT = {
    "windwardline-com" => "hello",
    "windwardline-labs" => "labs",
    "windwardline-media" => "media",
    "windwardline-strategy" => "strategy",
    "portfolio" => "mlp",
    "windwardline" => "mlp"
  }.freeze
  DEFAULT_CONTACT = "help"
  SENDER = "login"
  # Publishes nothing. The checker's visibility audit fails if it turns public.
  UNPUBLISHED = %w[ops].freeze
  # The files that state the rule name every address in it.
  RULE_FILES = { "windwardline" => %w[FLEET.md scripts/contact_addresses.rb] }.freeze

  # History, tests, agent contracts, licences, lockfiles and binaries.
  SKIPPED = %r{
    \Adocs/ |
    (?:\A|/)(?:tests?|__tests__|e2e|(?-i:[A-Za-z0-9]*Tests))/ |
    \.(?:test|spec)\.[a-z]+\z | -test\.(?:sh|rb|mjs)\z | (?:\A|/)test_[^/]*\.(?:py|sh)\z |
    (?:\A|/)(?:LICENSE|AGENTS\.md|CLAUDE\.md|package-lock\.json|pnpm-lock\.yaml|yarn\.lock|bun\.lockb?)\z |
    \.(?:png|jpe?g|webp|gif|avif|heic|ico|icns|woff2?|ttf|otf|pdf|mp4|mov|webm|mp3|m4a|wav|zip|gz)\z
  }xi.freeze
  # Files whose text a reader sees, where the sender address may not appear.
  RENDERED = /\.(?:html?|mdx?|txt|[jt]sx|astro|vue|svelte|svg|xml|swift|strings|json)\z/i.freeze
  # Files that can put a contact on a page or screen.
  SITE = /\.(?:html?|mdx|[cm]?[jt]sx?|astro|vue|svelte|swift)\z/i.freeze
  NOT_SITE = %r{\A(?:scripts|\.github|supabase)/}.freeze

  AT = /%40|&#0*64;|&#x0*40;|&commat;|\\u0040|\\x40/i.freeze
  ADDRESS = /(?<![A-Za-z0-9._%+\-])([A-Za-z0-9._%+\-]*)@((?:[A-Za-z0-9\-]+\.)+[A-Za-z]{2,})(?![A-Za-z0-9\-])/.freeze
  WHOLE = /\A[a-z0-9._%+\-]+@[a-z0-9.\-]+\z/.freeze
  # An escape or encoded space that ends just before an address is not part of it.
  ESCAPE = /\\[nrt]|\\u00(?:3c|20)|%(?:20|3c|0a|0d)/i.freeze
  # A known role joined to a host the source computes.
  ROLE_JOINED = /\b(help|hello|labs|media|strategy|mlp|login|support)@(?:\$\{|\\\(|["'`]\s*\+)/i.freeze
  # target, query, and whether the string is then joined to another.
  MAILTO = /mailto:([^"'`?\s<>()\\&]*)([^"'`\s<>]*)(["'`]\s*\+)?/i.freeze
  MAILTO_LINK = /mailto:(?:[^?"'`\s]|["'`]\s*\+)/i.freeze
  PERSONAL = /\A(?:
    (?:gmail|googlemail|icloud|outlook|hotmail|live|msn|yahoo|ymail|aol|protonmail|fastmail|gmx|zoho)\.(?:com|net|co\.[a-z]{2}|com\.[a-z]{2}|[a-z]{2}) |
    (?:me|mac|mail|hey|duck|tutanota|rocketmail)\.com | proton\.me | pm\.me | (?:att|comcast|verizon)\.net
  )\z/xi.freeze
  RESEND_SEND = %r{api\.resend\.com/emails|\bemails\.send\(}.freeze
  REPLY_TO = /reply[_-]?to/i.freeze
  COMMENT_LINE = %r{^\s*(?://|/\*|\*).*$}.freeze

  module_function

  def contact_for(repo)
    CONTACT.fetch(repo, DEFAULT_CONTACT)
  end

  def read?(repo, path)
    !path.match?(SKIPPED) && !RULE_FILES.fetch(repo, []).include?(path)
  end

  # [[kind, message], ...] for one repository's files. Kind :contact is a contact
  # that is missing, which a hold may excuse; :address is one that is wrong.
  def findings(repo, files)
    contact = contact_for(repo)
    texts = files.transform_values { |text| text.gsub(AT, "@") }
    found = texts.flat_map do |path, text|
      text.each_line.with_index(1).flat_map do |line, number|
        line_findings(contact, path, line).map { |message| [:address, "#{path}:#{number}: #{message}"] }
      end
    end
    texts.each do |path, text|
      next if path.end_with?(".md") || !text.match?(RESEND_SEND) || text.match?(REPLY_TO)

      found << [:contact, "#{path}: sends through Resend with no Reply-To of #{contact}@#{DOMAIN}"]
    end
    if live?(texts["SECURITY.md"]) && !visible_contact?(contact, texts)
      found << [:contact, "no visible contact: no page or screen links to #{contact}@#{DOMAIN}"]
    end
    found
  end

  def line_findings(contact, path, line)
    addressed = []
    messages = line.scan(MAILTO).flat_map do |target, query, joined|
      main = recipients(target)
      copied = query.scan(/[?&;](?:cc|bcc|to)=([^&]*)/i).flat_map { |value, _| recipients(value) }
      addressed.concat(main + copied)
      main.map { |a| mailto_finding(contact, a) || subject_finding(contact, a, query, joined) } +
        copied.map { |a| mailto_finding(contact, a) }
    end
    line.scan(ROLE_JOINED) do |role, _|
      next if role.downcase == SENDER && !path.match?(RENDERED)

      messages << "an address assembled from pieces at #{role.downcase}@ cannot be checked; write it whole"
    end
    line.gsub(ESCAPE, " ").scan(ADDRESS) do |local, host|
      next if addressed.include?("#{local}@#{host}".downcase)

      messages << address_finding(contact, path, local.downcase, host.downcase)
    end
    messages.compact.uniq
  end

  def recipients(list)
    list.downcase.split(",").map { |a| a.sub(/[.,;:]+\z/, "") }.grep(WHOLE)
  end

  def mailto_finding(contact, address)
    return "#{address} is the sign-in sender and is never shown as a contact" if address == "#{SENDER}@#{DOMAIN}"

    "#{address} is not this repository's contact, #{contact}@#{DOMAIN}" unless address == "#{contact}@#{DOMAIN}"
  end

  # A subject built by code is not readable here; a literal one is.
  def subject_finding(contact, address, query, joined)
    return unless contact == DEFAULT_CONTACT

    subject = query[/[?&;]subject=(.*)/i, 1]
    return if joined && subject.to_s.empty?
    return if subject ? subject.match?(/\A(?:\$|\{|\\\(|(?:%5B|\[|&#91;)[^%\]&])/i) : query.match?(/\$\{|\\\(/)

    "#{address} needs a subject that names the app, as [Pathfinder] Help"
  end

  def address_finding(contact, path, local, host)
    address = "#{local}@#{host}"
    return "#{address} is a personal mailbox" if host.match?(PERSONAL) && !local.empty?
    return unless host == DOMAIN || host.end_with?(".#{DOMAIN}")
    return "an address assembled from pieces at #{address} cannot be checked; write it whole" if local.empty?
    return if address == "#{contact}@#{DOMAIN}"
    return "#{address} is not this repository's contact, #{contact}@#{DOMAIN}" unless address == "#{SENDER}@#{DOMAIN}"

    "#{address} is the sign-in sender and is never shown as a contact" if path.match?(RENDERED)
  end

  # A repository is a live product when SECURITY.md names a production origin.
  def live?(security)
    security.to_s.scan(%r{https://([A-Za-z0-9.-]+\.[A-Za-z]{2,})}).flatten.any? { |host| !host.downcase.match?(/(?:\A|\.)github\.com\z/) }
  end

  # The address and a mailto link, in source that renders, outside comments. They
  # may sit in different files: LevelFlow builds its link from one constant. A
  # share link, which names no recipient, does not count.
  def visible_contact?(contact, texts)
    site = texts.select { |path, _| path.match?(SITE) && !path.match?(NOT_SITE) }.values
                .map { |text| text.gsub(/<!--.*?-->/m, "").gsub(%r{/\*.*?\*/}m, "").gsub(COMMENT_LINE, "") }
    site.any? { |t| t.match?(/(?<![A-Za-z0-9._%+\-])#{Regexp.escape("#{contact}@#{DOMAIN}")}/i) } &&
      site.any? { |t| t.match?(MAILTO_LINK) }
  end

  # --- audit -----------------------------------------------------------------

  def source_blobs(repo, sha)
    tree = JSON.parse(MediaProvenance.gh_get("repos/#{MediaProvenance::OWNER}/#{repo}/git/trees/#{sha}?recursive=1")
                                     .dup.force_encoding(Encoding::UTF_8))
    raise Incomplete, "#{repo} tree at #{sha} had an unexpected shape" unless tree.is_a?(Hash) && tree["tree"].is_a?(Array)
    raise Incomplete, "#{repo} tree at #{sha} was truncated; its source is incomplete" if tree["truncated"]

    found = tree["tree"].select { |e| e["type"] == "blob" && read?(repo, e["path"].to_s) }.map { |e| [e["path"], e["sha"]] }
    bad = found.find { |_, blob| !blob.to_s.match?(/\A[0-9a-f]{40}\z/) }
    raise Incomplete, "#{repo} tree at #{sha} named #{bad[0]} with a malformed blob SHA" if bad
    raise Incomplete, "#{repo} holds no user-facing source; nothing was examined" if found.empty?

    found
  rescue JSON::ParserError
    raise Incomplete, "#{repo} tree at #{sha} was malformed JSON"
  end

  # Fetches each distinct blob once: canonical files are identical fleet-wide.
  def fetch_all(blobs)
    queue = Queue.new
    blobs.each { |job| queue << job }
    texts = {}
    errors = []
    lock = Mutex.new
    Array.new([MediaProvenance::WORKERS, blobs.size].min) do
      Thread.new do
        while errors.empty?
          repo, sha = begin
            queue.pop(true)
          rescue ThreadError
            break
          end
          begin
            text = MediaProvenance.fetch_blob(repo, sha).dup.force_encoding(Encoding::UTF_8).scrub("?")
            lock.synchronize { texts[sha] = text }
          rescue Incomplete => e
            lock.synchronize { errors << e.message }
          end
        end
      end
    end.each(&:join)
    raise Incomplete, errors.first unless errors.empty?

    texts
  end

  def audit(rows, held, out: $stdout)
    unknown = held - rows.map(&:first)
    raise Incomplete, "held repositories not in the fleet: #{unknown.join(" ")}" unless unknown.empty?

    population = rows.reject { |repo, _| UNPUBLISHED.include?(repo) }
                     .map { |repo, sha| [repo, source_blobs(repo, sha)] }
    raise Incomplete, "no published repository was given; nothing was examined" if population.empty?

    texts = fetch_all(population.flat_map { |repo, blobs| blobs.map { |_, sha| [repo, sha] } }.uniq(&:last))
    files = 0
    failed = 0
    excused = 0
    out.puts format("%-22s %s", "REPO", "CONTACT ADDRESSES THE RULE DOES NOT ALLOW (empty = conformant)")
    population.each do |repo, blobs|
      files += blobs.size
      found = findings(repo, blobs.to_h { |path, sha| [path, texts.fetch(sha)] })
      gaps, wrong = found.partition { |kind, _| held.include?(repo) && kind == :contact }
      gaps.each { |_, message| out.puts format("%-22s %s", repo, "#{message} (held, FLEET.md \"Held repos\")") }
      wrong << [:hold, "contact-addresses:hold-premise-stale — the gap is closed; remove the hold"] if held.include?(repo) && gaps.empty?
      wrong.each { |_, message| out.puts format("%-22s %s", repo, message) }
      excused += gaps.size
      failed += wrong.size
    end
    summary = "#{files} file(s) across #{population.size} repo(s)"
    if failed.positive?
      out.puts "Contact addresses: #{failed} finding(s), #{excused} held — #{summary}."
      1
    elsif excused.positive?
      out.puts "Contact addresses: no wrong address, #{excused} missing contact(s) held — #{summary}."
      0
    else
      out.puts "Contact addresses conformant — #{summary}."
      0
    end
  end

  def main(argv)
    unless argv[0] == "audit" && argv[1] == "--snapshot-manifest" && [4, 5].include?(argv.size) && argv[3].match?(/\A[1-9][0-9]*\z/)
      warn "usage: contact_addresses.rb audit --snapshot-manifest FILE COUNT [HELD]"
      return 2
    end
    audit(MediaProvenance.read_manifest(argv[2], argv[3].to_i), argv[4].to_s.split)
  rescue Incomplete => e
    warn "ERROR: CONTACT ADDRESS AUDIT INCOMPLETE — #{e.message}"
    2
  rescue StandardError => e
    # An uncaught exception exits 1, which the checker would read as drift.
    warn "ERROR: CONTACT ADDRESS AUDIT INCOMPLETE — #{e.class}: #{e.message}"
    2
  end
end

exit(ContactAddresses.main(ARGV)) if $PROGRAM_NAME == __FILE__
