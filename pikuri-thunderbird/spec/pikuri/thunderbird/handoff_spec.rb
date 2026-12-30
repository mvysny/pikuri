# frozen_string_literal: true

# What each draft becomes; how Thunderbird opens it is ThunderbirdDesktop::Drafts' spec.
describe Pikuri::Thunderbird::Handoff do
  def fake = ThunderbirdDesktop::Testing::FakeDrafts

  before { @drafts = fake.new }

  def handoff = described_class.new(profile: nil, drafts: @drafts)

  it 'opens a new mail, saving nothing with the result' do
    assert handoff.opens_thunderbird?
    extra = handoff.mail(described_class::Mail.new(to: %w[a@x.com b@x.com], bcc: ['me@x.com'], subject: 'Hi', body: "One\nTwo"))
    assert_equal({}, extra)
    assert_equal [fake::OpenedMail.new(to: %w[a@x.com b@x.com], cc: [], bcc: ['me@x.com'], subject: 'Hi', body: "One\nTwo")],
                 @drafts.opened
  end

  it 'opens a reply from its identity, threaded' do
    me = ThunderbirdDesktop::Accounts::Identity.new(email: 'me@x.com', name: 'Me')
    handoff.mail(described_class::Mail.new(from: me, to: ['a@x.com'], cc: ['b@x.com'], subject: 'Re: Hi', body: 'Yes.',
                                           thread: %w[1@x 2@x]))
    assert_equal [fake::OpenedReply.new(from: me, to: ['a@x.com'], cc: ['b@x.com'], subject: 'Re: Hi', thread: %w[1@x 2@x],
                                        body: 'Yes.')], @drafts.opened
  end

  it "keeps only a reply's well-formed Message-IDs, whichever Handoff gets it" do
    chain = (1..30).map { "m#{_1}@x" }
    mail = described_class::Mail.new(to: [], body: '', thread: ["evil\r\nBcc: e@x", *chain, 'm30@x', 'no-at-sign'])
    assert_equal ['m1@x', *chain.last(19)], mail.thread
  end

  it 'opens an event' do
    start = Time.utc(2026, 7, 20, 14)
    assert_equal({}, handoff.event(described_class::Event.new(title: 'Dentist', start:)))
    assert_equal [fake::OpenedEvent.new(title: 'Dentist', start:, finish: nil, all_day: false, location: nil, description: nil)],
                 @drafts.opened
  end
end
