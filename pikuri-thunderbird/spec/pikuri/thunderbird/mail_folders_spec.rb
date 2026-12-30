# frozen_string_literal: true

# How the folders are listed, and how a search words those it can't look into.
# Which names a folder goes by is ThunderbirdDesktop::MailFolder's spec.
describe Pikuri::Thunderbird::MailFolders do
  # Yields a mailbox with one mail in each of a few folders, and the search tool over it.
  def with_mailbox
    with_reader do |fake, reader|
      ['Inbox', 'Sent', 'Clients/Účty', 'Sale 50%'].each { |folder| fake.mail(from: 'b@x.example', subject: 'Hello', folder:) }
      fake.folder('Junk')
      yield reader.mail, Pikuri::Thunderbird::MailSearch.new(backend: reader.mail, profile: fake.profile), fake
    end
  end

  LISTING = <<~TEXT.chomp
    me@example.com
      INBOX, 1 message
      Sent, 1 message
      Trash, not searched
      Clients/Účty, 1 message
      Sale 50%, 1 message
      Junk, not searched
  TEXT

  describe 'thunderbird_mail_folders' do
    it 'lists every folder under its account' do
      with_mailbox do |backend, _|
        result = described_class.new(backend:).run({})
        assert_equal LISTING, result.content
        assert_equal 'Found 6 folders', result.summary
      end
    end

    it 'adds the other names a search takes, by account' do
      folders = [['Work', 'INBOX', ['Posteingang'], 1204, true], ['Home', 'Papierkorb', %w[trash Bin], 0, false]]
      folders.map! do |account, path, also, messages, searched|
        ThunderbirdDesktop::MailFolder.new(uri: '', account:, path:, also:, role: nil, messages:, searched:)
      end
      assert_equal <<~TEXT.chomp, described_class.listing(folders)
        Work
          INBOX (also: Posteingang), 1204 messages
        Home
          Papierkorb (also: trash, Bin), not searched
      TEXT
    end

    it 'says that the index is empty, not that every folder is' do
      with_reader do |_, reader|
        assert_match(/\AError: .*mail index is empty/, described_class.new(backend: reader.mail).run({}).to_s)
      end
    end
  end

  describe "thunderbird_mail_search's folder" do
    it 'finds the mail of a folder by its name, shown under its path, as in the read' do
      with_mailbox do |backend, tool|
        { 'účty' => 'Clients/Účty', 'sale 50%' => 'Sale 50%' }.each do |name, path|
          out = tool.run('folder' => name).to_s
          assert_match(/\A1 match .*folder: #{Regexp.escape(path)}$/m, out)
          read = Pikuri::Thunderbird::MailRead.new(backend:).run('message_id' => out[/^  id: (.+)$/, 1]).to_s
          assert_match(/^Folder: #{Regexp.escape(path)}$/, read)
        end
      end
    end

    it 'answers an unknown name with the folders there are' do
      with_mailbox do |_, tool|
        result = tool.run('folder' => 'Rechnungen')
        assert_equal "Error: no mail folder is named \"Rechnungen\".\nThe folders are:\n#{LISTING}", result.content
        assert_equal 'Error: no mail folder is named "Rechnungen".', result.summary
      end
    end

    it "says that a folder out of the index can't be searched, not that it is empty, nor advises including spam" do
      with_mailbox do |_, tool|
        out = tool.run('folder' => 'trash').to_s
        assert_match(/\AError: Thunderbird keeps Trash \(me@example\.com\) out of/, out)
        assert_match(/Global Search results"\.\z/, out)

        out = tool.run('folder' => 'junk').to_s
        assert_match(/\AError: .*Spam is never searched: for a spam or junk folder, tell the user to look there/, out)
        assert_match(/For any other folder, tell the user how to include it/, out)
      end
    end

    it 'names the folders it left out beside those it searched, a Trash only in the note every search has' do
      with_mailbox do |_, tool, fake|
        fake.mail(from: 'b@x.example', subject: 'Old', folder: 'Archive')
        fake.folder('Work/Archive', searched: false)
        [{ 'folder' => 'archive' }, { 'folder' => 'archive', 'query' => 'nonsuch' }].each do |args|
          out = tool.run(args).to_s
          refute_match(/\AError/, out)
          assert_match(%r{^Thunderbird keeps Work/Archive \(me@example\.com\) out of}, out)
        end

        fake.mail(from: 'b@x.example', subject: 'Old', folder: 'Work/Trash')
        out = tool.run('folder' => 'trash').to_s
        assert_match(/Not searched: the Trash of me@example\.com/, out)
        refute_match(/Thunderbird keeps/, out)
      end
    end

    it 'blames an empty index, not the folder' do
      with_reader do |fake, reader|
        tool = Pikuri::Thunderbird::MailSearch.new(backend: reader.mail, profile: fake.profile)
        %w[Rechnungen trash inbox].each { assert_match(/mail index is empty/, tool.run('folder' => _1).to_s, _1) }
      end
    end
  end
end
