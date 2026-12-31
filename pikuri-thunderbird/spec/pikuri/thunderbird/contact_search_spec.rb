# frozen_string_literal: true

# How a contact reads; whom a name finds is ThunderbirdDesktop::Contacts' spec.
describe Pikuri::Thunderbird::ContactSearch do
  it 'renders ranked Name <addr> candidates with a familiarity signal' do
    with_reader do |fake, reader|
      fake.mail(from: 'Martin Vysny <martin@vysny.example>', subject: 'Hi')
      fake.mail(from: ThunderbirdDesktop::Testing::FakeProfile::USER, to: ['Martin Vysny <martin@vysny.example>'],
                subject: 'Hi', folder: 'Sent')
      # A spoofer, writing under the contact's name.
      fake.mail(from: 'Martin Vysny <evil@phish.example>', subject: 'Urgent')

      result = described_class.new(backend: reader.contacts).run('query' => 'martin')
      assert_equal 'Found 2 contacts', result.summary
      assert_equal <<~TEXT.chomp, result.content
        2 contacts (best first):

        Martin Vysny <martin@vysny.example>
          you have sent mail to this address 1× (2 appearances in all) — an established contact.

        Martin Vysny <evil@phish.example>
          appears only in received mail (1×); you have never sent here, so verify the address before using it.
      TEXT
    end
  end

  it 'says who is in the address book, and asks for no check of an address there' do
    with_reader do |fake, reader|
      fake.contact('Mary Smith', ['mary@x.example', 'mary@home.example', 'mary@work.example'], nickname: 'Grandma')
      fake.mail(from: ThunderbirdDesktop::Testing::FakeProfile::USER, to: ['mary@x.example'], subject: 'Hi', folder: 'Sent')
      fake.mail(from: 'mary@home.example', subject: 'Hi')

      assert_equal <<~TEXT.chomp, described_class.new(backend: reader.contacts).run('query' => 'grandma').content
        3 contacts (best first):

        Mary Smith <mary@x.example>
          in the address book; you have sent mail to this address 1× (1 appearances in all) — an established contact.

        Mary Smith <mary@home.example>
          in the address book; appears in received mail (1×), and you have never sent here.

        Mary Smith <mary@work.example>
          in the address book; no mail with this address was found, and you have never sent here.
      TEXT
    end
  end

  it 'names an address book that it could not search, after the hits and on an empty result' do
    with_reader do |fake, reader|
      fake.mail(from: 'mira@lumo.example', subject: 'Hi')
      fake.contact('Jon Snow', ['jon@acme.example'], book: 'Work')
      path = Dir.glob(File.join(fake.profile.dir, 'abook*.sqlite')).max_by { |file| File.mtime(file) }
      File.write(path, 'not a database')

      tool = described_class.new(backend: reader.contacts)
      %w[mira jon].zip([1, 0]) do |query, found|
        result = tool.run('query' => query)
        assert_equal "Found #{found} contact#{'s' unless found == 1}", result.summary
        assert_match(/^Not searched, .*\n- Work: this address book's file can't be read/, result.content)
      end
    end
  end

  it 'finds somebody in the address book while the mail index is empty, and says that it is' do
    with_reader do |fake, reader|
      fake.contact('Jon Snow', ['jon@acme.example'])
      result = described_class.new(backend: reader.contacts).run('query' => 'jon')
      assert_equal 'Found 1 contact', result.summary
      assert_match(/- mail index: it holds no mail.*Turn on search across all email accounts/, result.content)
    end
  end

  it 'reports no match plainly' do
    with_reader do |fake, reader|
      fake.mail(from: 'mira@lumo.example', subject: 'Hi')
      assert_match(/No contacts found/, described_class.new(backend: reader.contacts).run('query' => 'zzznobody').to_s)
    end
  end

  it 'Errors, naming the setting, when the index holds no mail at all' do
    with_reader do |_, reader|
      out = described_class.new(backend: reader.contacts).run('query' => 'martin').to_s
      assert_match(/\AError: Thunderbird's mail index is empty.*Turn on search across all email accounts/, out)
    end
  end
end
