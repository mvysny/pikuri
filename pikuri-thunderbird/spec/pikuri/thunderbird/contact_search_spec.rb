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
