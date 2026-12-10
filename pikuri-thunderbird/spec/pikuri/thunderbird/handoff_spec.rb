# frozen_string_literal: true

require 'tmpdir'

describe Pikuri::Thunderbird::Handoff do
  # A Handoff whose launcher records what it would open, over a profile in +dir+.
  def handoff(dir)
    @opened = []
    opened = @opened
    launcher = Object.new
    launcher.define_singleton_method(:launch) { |arg| opened << arg }
    described_class.new(profile: Pikuri::Thunderbird::Profile.new(dir:, variant: :override), launcher:)
  end

  it 'opens a new mail as a mailto: URI, saving nothing with the result' do
    Dir.mktmpdir do |dir|
      h = handoff(dir)
      assert h.opens_thunderbird?
      extra = h.mail(Pikuri::Thunderbird::Handoff::Mail.new(to: %w[a@x.com b@x.com], bcc: ['me@x.com'],
                                                            subject: 'Hi', body: "One\nTwo"))
      assert_equal({}, extra)
      assert_equal ['mailto:a@x.com,b@x.com?bcc=me@x.com&subject=Hi&body=One%0ATwo'], @opened
    end
  end

  it 'opens a reply as a staged draft from its identity, threaded' do
    Dir.mktmpdir do |dir|
      me = Pikuri::Thunderbird::Accounts::Identity.new(email: 'me@x.com', name: 'Me')
      handoff(dir).mail(Pikuri::Thunderbird::Handoff::Mail.new(from: me, to: ['a@x.com'], subject: 'Re: Hi',
                                                               body: 'Yes.', thread: %w[1@x 2@x]))
      assert_equal File.join(dir, 'pikuri-outbox'), File.dirname(@opened.first)
      draft = Mail.new(File.binread(@opened.first))
      assert_equal [['me@x.com'], ['a@x.com'], 'Re: Hi', '2@x', %w[1@x 2@x]],
                   [draft.from, draft.to, draft.subject, draft.in_reply_to, draft.references]
    end
  end

  it "keeps only a reply's well-formed Message-IDs, whichever Handoff gets it" do
    chain = (1..30).map { "m#{_1}@x" }
    mail = Pikuri::Thunderbird::Handoff::Mail.new(to: [], body: '',
                                                  thread: ["evil\r\nBcc: e@x", *chain, 'm30@x', 'no-at-sign'])
    assert_equal ['m1@x', *chain.last(19)], mail.thread
  end

  it "opens an event as a staged .ics in Thunderbird's import wizard" do
    Dir.mktmpdir do |dir|
      start = Time.utc(2026, 7, 20, 14)
      assert_equal({}, handoff(dir).event(Pikuri::Thunderbird::Handoff::Event.new(title: 'Dentist', start:)))
      ics = File.read(@opened.first)
      assert_match(/^SUMMARY:Dentist\r$/, ics)
      assert_match(/^DTEND:20260720T150000Z\r$/, ics)
    end
  end
end
