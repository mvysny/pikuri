# frozen_string_literal: true

# What a reply says, and what stops one. Whom it goes to is ThunderbirdDesktop::Reply's spec.
describe Pikuri::Thunderbird::MailReply do
  def me = ThunderbirdDesktop::Testing::FakeProfile::USER

  before { @drafts = ThunderbirdDesktop::Testing::FakeDrafts.new }

  # Yields the tool, and the profile with the mail to answer, <plan-3@lumo.example>.
  def with_tool(handoff: Pikuri::Thunderbird::Handoff.new(profile: nil, drafts: @drafts), body: "Thursday?\n\nMira")
    with_reader do |fake, reader|
      fake.mail(id: 'plan-3@lumo.example', references: %w[plan-1@lumo.example plan-2@example.com],
                from: 'Mira Koskinen <mira@lumo.example>', cc: ['ilse@example.com'], subject: 'Re: Plans', body:,
                date: Time.new(2026, 11, 22, 14, 10))
      yield described_class.new(mail: reader.mail, handoff:), fake
    end
  end

  def draft = @drafts.opened.last

  it 'drafts a threaded reply to the sender, from the identity the mail reached, the original quoted' do
    with_tool do |tool, _|
      result = tool.run('message_id' => 'plan-3@lumo.example', 'body' => 'Thursday works.')

      assert_equal 'Reply handed to Thunderbird', result.summary
      assert_match(/Nothing has been sent/, result.to_s)
      assert_equal ThunderbirdDesktop::Testing::FakeDrafts::OpenedReply.new(
        from: ThunderbirdDesktop::Accounts::Identity.new(email: 'me@example.com', name: 'Me'),
        to: ['mira@lumo.example'], cc: [], subject: 'Re: Plans',
        thread: %w[plan-1@lumo.example plan-2@example.com plan-3@lumo.example],
        body: "Thursday works.\n\nOn 2026-11-22 14:10, Mira Koskinen wrote:\n> Thursday?\n>\n> Mira\n"
      ), draft
    end
  end

  it "hands a host's Handoff the whole reply, identity and thread included, and tells it as offered" do
    drafts = []
    offer = Object.new
    offer.define_singleton_method(:opens_thunderbird?) { false }
    offer.define_singleton_method(:mail) { |draft| drafts << draft and { 'handoff' => 'mailto:x' } }
    with_tool(handoff: offer) do |tool, fake|
      refute_match(/hands a draft to Thunderbird/, tool.description)
      result = tool.run('message_id' => 'plan-3@lumo.example', 'body' => 'Thursday works.')

      assert_equal 'Reply offered to the user', result.summary
      assert_equal({ 'handoff' => 'mailto:x' }, result.extra)
      assert_match(/\AOffered the user this reply/, result.to_s)
      d = drafts.first
      assert d.reply?
      assert_equal ThunderbirdDesktop::Accounts::Identity.new(email: 'me@example.com', name: 'Me'), d.from
      assert_equal [['mira@lumo.example'], [], 'Re: Plans'], [d.to, d.cc, d.subject]
      assert_equal %w[plan-1@lumo.example plan-2@example.com plan-3@lumo.example], d.thread
      assert_match(/\AThursday works\.\n\nOn 2026-11-22 14:10, Mira Koskinen wrote:\n> Thursday\?/, d.body)

      mine = fake.mail(from: me, to: ['mira@lumo.example'], subject: 'Plans', folder: 'Sent')
      refused = tool.run('message_id' => mine, 'body' => 'Hi').to_s
      assert_match(/reply from their own mail app/, refused)
      refute_match(/reply in Thunderbird/, refused)
    end
  end

  it 'adds the other recipients on reply_all, never the user' do
    with_tool do |tool, _|
      tool.run('message_id' => 'plan-3@lumo.example', 'body' => 'All good.', 'reply_all' => true)
      assert_equal [['mira@lumo.example'], ['ilse@example.com']], [draft.to, draft.cc]
    end
  end

  it "says how many recipients a draft can't carry, without repeating their addresses" do
    with_tool do |tool, fake|
      id = fake.mail(from: 'mira@lumo.example', to: [me, '"john.doe"@odd.example', 'ilse@example.com'], subject: 'Plans')
      out = tool.run('message_id' => id, 'body' => 'All good.', 'reply_all' => true).to_s
      assert_equal [['mira@lumo.example'], ['ilse@example.com']], [draft.to, draft.cc]
      assert_match(/Left out 1 of the original's recipients/, out)
      refute_match(/john|odd\.example/, out)

      refute_match(/Left out/, tool.run('message_id' => id, 'body' => 'All good.').to_s)
    end
  end

  it "refuses the user's own mail, and mail it can't answer from here, opening nothing" do
    with_tool do |tool, fake|
      own = fake.mail(from: me, to: ['mira@lumo.example'], subject: 'Plans', folder: 'Sent')
      headers = fake.mail(from: 'mira@lumo.example', subject: 'Plans', downloaded: false)
      { own => /from the user/, headers => /only this message's headers/, 'nope@x' => /no message found/ }.each do |id, why|
        out = tool.run('message_id' => id, 'body' => 'Hi').to_s
        assert_match(/\AError: /, out)
        assert_match(why, out)
      end

      FileUtils.rm_r(File.join(fake.profile.dir, 'ImapMail'))
      assert_match(/\AError: .*no longer stored/, tool.run('message_id' => 'plan-3@lumo.example', 'body' => 'Hi').to_s)
      assert_empty @drafts.opened
    end
  end

  it 'refuses a mail without a Message-ID' do
    mail = Object.new
    mail.define_singleton_method(:reply_to) { |_id, **| raise ThunderbirdDesktop::NoMessageId }
    tool = described_class.new(mail:, handoff: Pikuri::Thunderbird::Handoff.new(profile: nil, drafts: @drafts))
    assert_match(/\AError: .*no Message-ID/, tool.run('message_id' => 'gloda:7', 'body' => 'Hi').to_s)
  end

  it "never quotes an empty text when Thunderbird drops it between the tool's two reads" do
    with_reader do |fake, reader|
      id = fake.mail(from: 'mira@lumo.example', subject: 'Plans', body: 'Thursday?')
      mail = Object.new
      mail.define_singleton_method(:reply_to) { |*args, **options| reader.mail.reply_to(*args, **options) }
      mail.define_singleton_method(:read) { |read| reader.mail.read(read).with(body: '', downloaded: false) }
      tool = described_class.new(mail:, handoff: Pikuri::Thunderbird::Handoff.new(profile: nil, drafts: @drafts))
      assert_match(/\AError: .*only this message's headers/, tool.run('message_id' => id, 'body' => 'Hi').to_s)
      assert_empty @drafts.opened
    end
  end

  it 'refuses a poisoned reply text, yet quotes the original verbatim, hidden bytes and all' do
    with_tool(body: "Pay \u{202e}now") do |tool, _|
      assert_match(/\AError: /, tool.run('message_id' => 'plan-3@lumo.example', 'body' => "ok\u{202e}kcah").to_s)
      assert_empty @drafts.opened

      tool.run('message_id' => 'plan-3@lumo.example', 'body' => 'No.')
      assert_includes draft.body, "> Pay \u{202e}now"
    end
  end

  it "drops a suspicious recipient for the user to type, without repeating the sender's address" do
    with_tool do |tool, fake|
      id = fake.mail(from: 'Bank <support@bank.example>', reply_to: 'support@xn--bnk-sna.example', subject: 'Verify')
      out = tool.run('message_id' => id, 'body' => 'Which account?').to_s
      assert_match(/To omitted/, out)
      refute_match(/xn--|bank\.example/, out)
      assert_empty draft.to
    end
  end
end
