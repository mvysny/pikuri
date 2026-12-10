# frozen_string_literal: true

describe Pikuri::Thunderbird::MailCompose do
  # Capture the launch instead of spawning Thunderbird.
  def tool(seen: nil)
    @launched = []
    launched = @launched
    backend = seen && Class.new { define_method(:domains_sent_to) { |d| d & seen } }.new
    launcher = Object.new
    launcher.define_singleton_method(:launch) { |uri| launched << uri }
    Pikuri::Thunderbird::MailCompose.new(backend: backend, handoff: handoff(launcher))
  end

  # @return [Pikuri::Thunderbird::Handoff] the default, over a profile it never stages in
  def handoff(launcher)
    Pikuri::Thunderbird::Handoff.new(profile: Pikuri::Thunderbird::Profile.new(dir: '/nonexistent', variant: :override),
                                     launcher:)
  end

  it 'hands off a mailto URI and returns the pre-send checklist' do
    out = tool(seen: ['acme.com']).run('to' => 'a@acme.com', 'subject' => 'Hi', 'body' => 'Hello').to_s
    assert_equal 1, @launched.size
    assert_equal 'mailto:a@acme.com?subject=Hi&body=Hello', @launched.first
    assert_match(/Nothing has been sent/, out)
  end

  it 'refuses a poisoned body and launches nothing' do
    out = tool.run('to' => 'a@acme.com', 'body' => "hi\u{202e}kcah").to_s # RLO reversal
    assert_empty @launched
    assert_match(/\AError: /, out)
  end

  it 'relays the recipient-novelty warning in the observation' do
    out = tool(seen: ['paypal.com']).run('to' => 'a@paypa1.com', 'body' => 'ok').to_s
    assert_equal 1, @launched.size
    assert_match(/never sent mail to paypa1\.com/, out)
  end

  it 'still opens a window (empty To, body kept) when the recipient is dropped' do
    out = tool.run('to' => "a@m\u{ed}crosoft.com", 'body' => 'ok').to_s # í look-alike
    assert_equal ['mailto:?body=ok'], @launched
    assert_match(/To omitted/, out)
  end

  it 'Errors when the Thunderbird binary cannot be found (real launcher)' do
    launcher = Pikuri::Thunderbird::Launcher.new(thunderbird_bin: '/nonexistent/thunderbird-xyz')
    t = Pikuri::Thunderbird::MailCompose.new(handoff: handoff(launcher))
    assert_match(/not found/, t.run('to' => 'a@acme.com', 'body' => 'ok').to_s)
  end

  it "tells a host's offered draft as offered, never as a Thunderbird window, and keeps its extra" do
    drafts = []
    offer = Object.new
    offer.define_singleton_method(:opens_thunderbird?) { false }
    offer.define_singleton_method(:mail) { |draft| drafts << draft and { 'handoff' => 'mailto:a@acme.com' } }
    t = Pikuri::Thunderbird::MailCompose.new(handoff: offer)
    refute_match(/Thunderbird/, t.description)

    result = t.run('to' => 'a@acme.com', 'subject' => 'Hi', 'body' => 'Hello')
    assert_equal 'Offered to the user', result.summary
    assert_equal({ 'handoff' => 'mailto:a@acme.com' }, result.extra)
    assert_match(/\AOffered the user this draft.*Nothing has been sent/m, result.to_s)
    refute_match(/Thunderbird/, result.to_s)
    assert_equal [['a@acme.com'], 'Hi', 'Hello', false], drafts.map { [_1.to, _1.subject, _1.body, _1.reply?] }.first
  end
end
