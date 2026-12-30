# frozen_string_literal: true

describe Pikuri::Thunderbird::Extension do
  Extension = Pikuri::Thunderbird::Extension

  # Records what an extension wires — the Extension only touches these two.
  class FakeConfigurator
    attr_reader :tools, :closers

    def initialize
      @tools = []
      @closers = []
    end

    def add_tool(tool) = @tools << tool
    def on_close(&blk) = @closers << blk
  end

  # Yields the folder of a made-up Thunderbird profile and one for the copies.
  #
  # @param index [Boolean] whether it has a mail index.
  # @param calendar [Boolean] whether it has a calendar store.
  def with_profile(index: true, calendar: true)
    Dir.mktmpdir do |dir|
      profile = ThunderbirdDesktop::Testing::FakeProfile.create(File.join(dir, 'profile')) do |fake|
        fake.event(title: 'Standup', start: Time.utc(2026, 5, 1, 7))
      end
      File.delete(profile.gloda_path) unless index
      File.delete(profile.calendar_local_db) unless calendar
      yield profile.dir, File.join(dir, 'cache')
    end
  end

  def tool_names(dir, cache)
    c = FakeConfigurator.new
    Extension.new(profile_dir: dir, cache_dir: cache).configure(c)
    [c, c.tools.map(&:name)]
  end

  it 'wires all inbound tools when Gloda + a calendar store are present' do
    with_profile do |dir, cache|
      c, names = tool_names(dir, cache)
      assert_equal %w[thunderbird_mail_search thunderbird_mail_folders thunderbird_mail_read thunderbird_mail_attachment_read
                      thunderbird_contact_search
                      thunderbird_calendar_search thunderbird_calendar_read].sort,
                   names.sort
      assert_equal 1, c.closers.size, 'one reader serves mail, contacts and calendar'
      c.tools.find { _1.name == 'thunderbird_calendar_search' }.run('query' => 'standup')
      refute_empty Dir.glob(File.join(cache, '**', '*.sqlite*'))
      c.closers.each(&:call)
      assert_empty Dir.glob(File.join(cache, '**', '*.sqlite*')), 'the copies go with the agent'
    end
  end

  it 'wires only the mail tools when surfaces: %i[mail]' do
    with_profile do |dir, cache|
      c = FakeConfigurator.new
      ext = Extension.new(profile_dir: dir, cache_dir: cache, surfaces: %i[mail])
      ext.configure(c)
      assert_equal %w[thunderbird_mail_search thunderbird_mail_folders thunderbird_mail_read thunderbird_mail_attachment_read].sort,
                   c.tools.map(&:name).sort
      assert ext.mail_wired?
    end
  end

  # The case a knob added without a spec gets wrong quietly: #configure
  # discovers a profile and wires per surface, so a mail-only host on a box
  # with no Gloda index must end up with *nothing* — not a bare calendar.
  it 'wires nothing when the only requested surface has no store' do
    with_profile(index: false) do |dir, cache|
      c = FakeConfigurator.new
      ext = Extension.new(profile_dir: dir, cache_dir: cache, surfaces: %i[mail])
      ext.configure(c)
      assert_empty c.tools
      refute ext.mail_wired?
      assert_empty ext.system_prompt_snippets, 'nothing wired ⇒ nothing claimed'
    end
  end

  it 'reports mail_wired? false when mail was not requested, index or no index' do
    with_profile(calendar: false) do |dir, cache|
      ext = Extension.new(profile_dir: dir, cache_dir: cache, surfaces: %i[contacts])
      ext.configure(FakeConfigurator.new)
      refute ext.mail_wired?
    end
  end

  it 'raises on an unknown surface name rather than narrowing silently' do
    Dir.mktmpdir do |cache|
      err = assert_raises(ArgumentError) { Extension.new(cache_dir: cache, surfaces: %i[mail mailbox]) }
      assert_match(/mailbox/, err.message)
    end
  end

  it 'describes only the wired surfaces in the usage snippet' do
    with_profile do |dir, cache|
      ext = Extension.new(profile_dir: dir, cache_dir: cache, surfaces: %i[mail])
      ext.configure(FakeConfigurator.new)
      snippet = ext.system_prompt_snippets.first
      assert_match(/local Thunderbird mail/, snippet)
      assert_match(/untrusted/, snippet)
      assert_match(/Search before you answer/, snippet, 'shared discipline still contributed')
      refute_match(/calendar/, snippet)
      refute_match(/contacts/, snippet)
    end
  end

  it 'claims no inbound surface when only an outbound tool is wired' do
    with_profile(calendar: false) do |dir, cache|
      ext = Extension.new(profile_dir: dir, cache_dir: cache, surfaces: [],
                          allow_compose_mail: true)
      ext.configure(FakeConfigurator.new)
      snippet = ext.system_prompt_snippets.first
      assert_match(/hand it off to Thunderbird/, snippet)
      refute_match(/Search before you answer/, snippet)
    end
  end

  it 'wires contact search on Gloda presence, not the compose flag' do
    with_profile(calendar: false) do |dir, cache|
      _, names = tool_names(dir, cache) # compose off
      assert_includes names, 'thunderbird_contact_search'
    end
  end

  it 'omits contact search when Gloda is absent' do
    with_profile(index: false) do |dir, cache|
      _, names = tool_names(dir, cache)
      refute_includes names, 'thunderbird_contact_search'
    end
  end

  it 'does not wire compose by default (no-egress by construction)' do
    with_profile(calendar: false) do |dir, cache|
      _, names = tool_names(dir, cache)
      refute_includes names, 'thunderbird_mail_compose'
      refute_includes names, 'thunderbird_mail_reply'
    end
  end

  it 'wires compose only when opted in' do
    with_profile(calendar: false) do |dir, cache|
      c = FakeConfigurator.new
      Extension.new(profile_dir: dir, cache_dir: cache, allow_compose_mail: true).configure(c)
      assert_includes c.tools.map(&:name), 'thunderbird_mail_compose'
      assert_includes c.tools.map(&:name), 'thunderbird_mail_reply'
    end
  end

  it 'does not wire calendar_create by default' do
    with_profile(index: false) do |dir, cache|
      _, names = tool_names(dir, cache)
      refute_includes names, 'thunderbird_calendar_create'
    end
  end

  it 'wires calendar_create only when opted in (independently of compose)' do
    with_profile(index: false) do |dir, cache| # create needs only a profile + binary
      c = FakeConfigurator.new
      Extension.new(profile_dir: dir, cache_dir: cache, allow_create_calendar_event: true).configure(c)
      names = c.tools.map(&:name)
      assert_includes names, 'thunderbird_calendar_create'
      refute_includes names, 'thunderbird_mail_compose'
    end
  end

  it 'wires compose even when Gloda is absent (novelty warn just degrades)' do
    with_profile(index: false) do |dir, cache|
      c = FakeConfigurator.new
      Extension.new(profile_dir: dir, cache_dir: cache, allow_compose_mail: true).configure(c)
      names = c.tools.map(&:name)
      assert_includes names, 'thunderbird_mail_compose'
      refute_includes names, 'thunderbird_mail_search'
      refute_includes names, 'thunderbird_mail_reply', 'no search, so no message id to answer'
    end
  end

  it 'omits mail tools when Gloda is absent but still wires calendar' do
    with_profile(index: false) do |dir, cache|
      _, names = tool_names(dir, cache)
      refute_includes names, 'thunderbird_mail_search'
      assert_includes names, 'thunderbird_calendar_search'
      assert_includes names, 'thunderbird_calendar_read'
    end
  end

  it 'omits mail and contact tools when Thunderbird has stopped indexing (a frozen index)' do
    with_profile do |dir, cache|
      File.write(File.join(dir, 'prefs.js'), %(user_pref("mailnews.database.global.indexer.enabled", false);\n))
      ext = Extension.new(profile_dir: dir, cache_dir: cache)
      c = FakeConfigurator.new
      ext.configure(c)
      names = c.tools.map(&:name)
      refute_includes names, 'thunderbird_mail_search'
      refute_includes names, 'thunderbird_contact_search'
      assert_includes names, 'thunderbird_calendar_search'
      refute ext.mail_wired?
    end
  end

  it 'registers calendar tools even with no calendar store (self-explaining empty state)' do
    with_profile(calendar: false) do |dir, cache|
      _, names = tool_names(dir, cache)
      assert_includes names, 'thunderbird_calendar_search'
    end
  end

  it 'finds the events of a calendar store Thunderbird created after the tools were wired' do
    with_profile do |dir, cache|
      store = File.join(dir, 'calendar-data')
      File.rename(store, "#{store}.later")
      c, = tool_names(dir, cache)
      search = c.tools.find { _1.name == 'thunderbird_calendar_search' }
      refute_includes search.run('query' => 'standup').to_s, 'id: '
      File.rename("#{store}.later", store)
      assert_includes search.run('query' => 'standup').to_s, 'Standup'
    end
  end

  it 'contributes the usage snippet (untrusted policy always, no draft stance inbound-only)' do
    with_profile do |dir, cache|
      ext = Extension.new(profile_dir: dir, cache_dir: cache) # both allow_ off
      ext.configure(FakeConfigurator.new)
      snippet = ext.system_prompt_snippets.first
      assert_match(/<thunderbird_usage>/, snippet)
      assert_match(/untrusted/, snippet)
      refute_match(/hand it off to Thunderbird/, snippet) # no draft stance yet
    end
  end

  it 'adds the draft-hand-off paragraph only when an outbound flag is wired' do
    with_profile(calendar: false) do |dir, cache|
      ext = Extension.new(profile_dir: dir, cache_dir: cache, allow_compose_mail: true)
      ext.configure(FakeConfigurator.new)
      assert_match(/hand it off to Thunderbird/, ext.system_prompt_snippets.first)
    end
  end

  it "hands a host's Handoff to every outbound tool, and its paragraph offers rather than opens Thunderbird" do
    with_profile(calendar: false) do |dir, cache|
      offer = Object.new
      offer.define_singleton_method(:opens_thunderbird?) { false }
      c = FakeConfigurator.new
      ext = Extension.new(profile_dir: dir, cache_dir: cache, allow_compose_mail: true,
                          allow_create_calendar_event: true, handoff: offer)
      ext.configure(c)
      outbound = c.tools.select { _1.name.match?(/compose|reply|create/) }
      assert_equal 3, outbound.size
      outbound.each { assert_same offer, _1.instance_variable_get(:@handoff), _1.name }
      snippet = ext.system_prompt_snippets.first
      assert_match(/offer it to the user/, snippet)
      refute_match(/hand it off to Thunderbird/, snippet)
    end
  end

  it "says so when it can't tell whether the index is kept current, and wires the mail tools" do
    with_profile do |dir, cache|
      File.delete(File.join(dir, 'prefs.js'))
      names = nil
      log = logged { _, names = tool_names(dir, cache) }
      assert_includes names, 'thunderbird_mail_search'
      assert_match(/INFO.*can't tell whether Thunderbird keeps .*Turn on search across all email accounts/, log)
    end
  end

  it 'warns when the profile has no mail index, naming the profile it read' do
    with_profile(index: false) do |dir, cache|
      log = logged { tool_names(dir, cache) }
      assert_match(/INFO.*Thunderbird profile: #{Regexp.escape(dir)} \(no mail index\)$/, log)
      assert_match(/WARN.*Gloda index absent/, log)
    end
  end

  it 'contributes no snippet when Thunderbird is not installed' do
    skip 'a real Thunderbird root exists on this host' if ThunderbirdDesktop::Profile.discover
    Dir.mktmpdir do |cache|
      ext = Extension.new(cache_dir: cache)
      ext.configure(FakeConfigurator.new)
      assert_empty ext.system_prompt_snippets
    end
  end

  it 'registers nothing when Thunderbird is not installed' do
    skip 'a real Thunderbird root exists on this host' if ThunderbirdDesktop::Profile.discover
    Dir.mktmpdir do |cache|
      c = FakeConfigurator.new
      Extension.new(cache_dir: cache).configure(c) # no profile_dir → auto-discover → nil
      assert_empty c.tools
    end
  end
end
