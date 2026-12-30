# frozen_string_literal: true

require 'tmpdir'
require 'sqlite3'

# The folder names, and how the search and the folder listing use them. The
# folderLocations rows follow what Thunderbird 162 wrote in German, for a server
# with English folder names and one with German ones.
describe Pikuri::Thunderbird::MailFolder do
  ALEX = 'imap://alex%40novak.example@127.0.0.1'
  PERSONAL = 'imap://alex.novak%40kotiposti.example@127.0.0.1'

  FOLDER_ROWS = [
    # id, folderURI, name, indexingPriority
    [1, "#{ALEX}/INBOX", 'Posteingang', 50],
    [2, "#{PERSONAL}/INBOX", 'Posteingang', 50],
    [3, "#{ALEX}/Sent", 'Sent', 60],
    [4, "#{ALEX}/Trash", 'Papierkorb', -1],
    [5, "#{ALEX}/INBOX/Sub", 'Sub', 20],
    # Renamed since it was indexed: the old row got the new URI, not the name.
    [6, "#{ALEX}/Clients", 'Projects', 20],
    [7, "#{ALEX}/Clients", 'Clients', 20],
    # Indexed before Thunderbird had decoded the name.
    [8, "#{ALEX}/&ANoBDQ-ty", '&ANoBDQ-ty', 20],
    [9, "#{PERSONAL}/Gesendet", 'Gesendet', 60],
    [10, "#{PERSONAL}/Papierkorb", 'Papierkorb', -1],
    [11, 'mailbox://nobody@Local%20Folders/Unsent%20Messages', 'Postausgang', -1]
  ].freeze

  # Yields the mail backend and the profile; every folder but the last holds
  # one mail, <m1@x> in folder 1 and so on.
  def with_mailbox(messages: 1..10, rows: FOLDER_ROWS, prefs: '')
    Dir.mktmpdir do |dir|
      path = File.join(dir, 'global-messages-db.sqlite')
      db = SQLite3::Database.new(path)
      db.execute_batch(<<~SQL)
        CREATE TABLE messagesText_content(docid INTEGER PRIMARY KEY, c0body, c1subject, c2attachmentNames, c3author, c4recipients);
        CREATE TABLE messages(id INTEGER PRIMARY KEY, folderID INTEGER, date INTEGER, headerMessageID TEXT, deleted INTEGER, jsonAttributes TEXT);
        CREATE TABLE folderLocations(id INTEGER PRIMARY KEY, folderURI TEXT, dirtyStatus INTEGER, name TEXT, indexingPriority INTEGER);
        CREATE TABLE attributeDefinitions(id INTEGER PRIMARY KEY, attributeType INTEGER, extensionName TEXT, name TEXT, parameter BLOB);
      SQL
      rows.each do |id, uri, name, priority|
        db.execute('INSERT INTO folderLocations VALUES (?,?,0,?,?)', [id, uri, name, priority])
        next if priority == -1 || !messages.include?(id)

        db.execute('INSERT INTO messagesText_content VALUES (?,?,?,?,?,?)', [id, 'Hello', "Mail #{id}", '', 'Bob <b@x>', 'me@x'])
        db.execute('INSERT INTO messages VALUES (?,?,?,?,0,NULL)', [id, id, 1_600_000_000_000_000 + id, "m#{id}@x"])
      end
      db.close
      File.write(File.join(dir, 'prefs.js'), <<~JS)
        user_pref("mail.server.server1.type", "imap");
        user_pref("mail.server.server1.hostname", "127.0.0.1");
        user_pref("mail.server.server1.userName", "alex@novak.example");
        user_pref("mail.server.server1.name", "Work");
        user_pref("mail.server.server1.trash_folder_name", "Trash");
        user_pref("mail.server.server2.type", "imap");
        user_pref("mail.server.server2.hostname", "127.0.0.1");
        user_pref("mail.server.server2.userName", "alex.novak@kotiposti.example");
        user_pref("mail.server.server2.trash_folder_name", "Papierkorb");
        #{prefs}
      JS
      gloda = Pikuri::Thunderbird::Gloda.new(gloda_path: path, cache_dir: File.join(dir, 'cache'))
      yield Pikuri::Thunderbird::Gloda::Mail.new(gloda:), Pikuri::Thunderbird::Profile.new(dir:, variant: :override)
      gloda.close
    end
  end

  # @param changed [Hash{Integer => Integer}] folder id => its indexingPriority.
  def rows_with(changed) = FOLDER_ROWS.map { |id, uri, name, priority| [id, uri, name, changed.fetch(id, priority)] }

  LISTING = <<~TEXT.chomp
    Work
      INBOX (also: Posteingang), 1 message
      Sent, 1 message
      Trash (also: Papierkorb), not searched
      INBOX/Sub, 1 message
      Clients (also: Projects), 2 messages
      Účty, 1 message
    alex.novak@kotiposti.example
      INBOX (also: Posteingang), 1 message
      Gesendet (also: sent), 1 message
      Papierkorb (also: trash), not searched
    nobody
      Unsent Messages (also: Postausgang), not searched
  TEXT

  describe '.path_of' do
    it 'is the name on the server, decoded' do
      { "#{ALEX}/INBOX/Sub" => 'INBOX/Sub',
        'imap://me%40x@imap.x/[Gmail]/All Mail' => '[Gmail]/All Mail',
        "#{ALEX}/&ANoBDQ-ty" => 'Účty',
        "#{ALEX}/R&-D" => 'R&D',
        # Not modified UTF-7, so left alone.
        "#{ALEX}/R&D-team" => 'R&D-team',
        'mailbox://nobody@Local%20Folders/Unsent%20Messages' => 'Unsent Messages',
        'mailbox://nobody@Local%20Folders/&ANoBDQ-ty' => '&ANoBDQ-ty',
        # Not an escape, or not one of UTF-8, so left alone.
        "#{ALEX}/Sale 50%" => 'Sale 50%',
        "#{ALEX}/50% off%20now" => '50% off now',
        "#{ALEX}/a%FFb" => 'a%FFb' }.each do |uri, path|
        assert_equal path, described_class.path_of(uri), uri
      end
      assert_nil described_class.path_of(nil)
    end
  end

  describe 'thunderbird_mail_folders' do
    it 'lists every folder under its account, with the other names a search takes' do
      with_mailbox do |backend, profile|
        result = Pikuri::Thunderbird::MailFolders.new(backend:, profile:).run({})
        assert_equal LISTING, result.content
        assert_equal 'Found 10 folders', result.summary
      end
    end

    it 'says that the index is empty, not that every folder is' do
      with_mailbox(messages: []) do |backend, profile|
        out = Pikuri::Thunderbird::MailFolders.new(backend:, profile:).run({}).to_s
        assert_match(/\AError: .*mail index is empty/, out)
      end
    end

    it "goes by a renamed folder's newer row" do
      { { 7 => -1 } => 'Clients (also: Projects), not searched',
        { 6 => -1 } => 'Clients (also: Projects), 1 message' }.each do |changed, line|
        with_mailbox(rows: rows_with(changed)) do |backend, profile|
          assert_includes described_class.all(backend:, profile:).map(&:to_s), line
        end
      end
    end
  end

  describe "thunderbird_mail_search's folder" do
    # @return [Array<String>] the ids of the mails found, or the error.
    def ids(tool, folder)
      out = tool.run('folder' => folder).to_s
      out.start_with?('Error:') ? out : out.scan(/^  id: (.+)$/).flatten.sort
    end

    it 'takes the path, its last part, the role and the local name, in any case' do
      with_mailbox do |backend, profile|
        tool = Pikuri::Thunderbird::MailSearch.new(backend:, profile:)
        { 'INBOX' => %w[m1@x m2@x], 'Inbox' => %w[m1@x m2@x], 'posteingang' => %w[m1@x m2@x],
          'sent' => %w[m3@x m9@x], 'Gesendet' => %w[m9@x],
          'INBOX/Sub' => %w[m5@x], '/inbox/sub/' => %w[m5@x], 'sub' => %w[m5@x],
          'Clients' => %w[m6@x m7@x], 'Projects' => %w[m6@x m7@x],
          'účty' => %w[m8@x], 'ÚČTY' => %w[m8@x], "U\u0301c\u030cty" => %w[m8@x] }.each do |folder, expected|
          assert_equal expected, ids(tool, folder), folder
        end
      end
    end

    it 'takes every name the listing prints' do
      with_mailbox do |backend, profile|
        described_class.all(backend:, profile:).each do |folder|
          printed = folder.to_s[/\A(.+), [^,]+\z/, 1]
          names = [printed[/\A(.+?)(?: \(also|\z)/, 1], *printed[/also: (.+)\)\z/, 1]&.split(', ')]
          names.each { |name| assert folder.named?(name), "#{name} for #{folder}" }
        end
      end
    end

    it 'shows a hit under its path, and so does the read' do
      with_mailbox do |backend, profile|
        out = Pikuri::Thunderbird::MailSearch.new(backend:, profile:).run('folder' => 'Projects').to_s
        assert_match(/folder: Clients$/, out)
        refute_match(/folder: Projects/, out)
        assert_match(/^Folder: Účty$/, Pikuri::Thunderbird::MailRead.new(backend:).run('message_id' => 'm8@x').to_s)
      end
    end

    it 'answers an unknown name with the folders there are' do
      with_mailbox do |backend, profile|
        result = Pikuri::Thunderbird::MailSearch.new(backend:, profile:).run('folder' => 'Rechnungen')
        assert_equal "Error: no mail folder is named \"Rechnungen\".\nThe folders are:\n#{LISTING}", result.content
        assert_equal 'Error: no mail folder is named "Rechnungen".', result.summary
      end
    end

    it 'says that a folder out of the index can\'t be searched, not that it is empty' do
      with_mailbox do |backend, profile|
        out = ids(Pikuri::Thunderbird::MailSearch.new(backend:, profile:), 'trash')
        assert_match(/\AError: Thunderbird keeps Trash \(Work\), Papierkorb \(alex\.novak@kotiposti\.example\) out of/, out)
        assert_match(/Global Search results"\.\z/, out)
      end
    end

    it 'names the folders it left out beside those it searched' do
      rows = [*FOLDER_ROWS, [12, "#{ALEX}/Archive", 'Archive', 20], [13, "#{PERSONAL}/Archive", 'Archive', -1]]
      with_mailbox(messages: 1..12, rows:) do |backend, profile|
        tool = Pikuri::Thunderbird::MailSearch.new(backend:, profile:)
        [{ 'folder' => 'archive' }, { 'folder' => 'archive', 'query' => 'nonsuch' }].each do |args|
          out = tool.run(args).to_s
          refute_match(/\AError/, out)
          assert_match(/^Thunderbird keeps Archive \(alex\.novak@kotiposti\.example\) out of/, out)
        end
        refute_match(/Thunderbird keeps/, tool.run('folder' => 'inbox').to_s)
      end
    end

    it "leaves a Trash it didn't search to the note every search has" do
      with_mailbox(rows: rows_with(4 => 20)) do |backend, profile|
        out = Pikuri::Thunderbird::MailSearch.new(backend:, profile:).run('folder' => 'trash').to_s
        assert_match(/Not searched: the Trash of alex\.novak@kotiposti\.example/, out)
        refute_match(/Thunderbird keeps/, out)
      end
    end

    it 'knows a Sent folder out of the index by the account that files its mail there' do
      prefs = %(user_pref("mail.identity.id2.fcc_folder", "#{PERSONAL}/Gesendet");)
      with_mailbox(rows: rows_with(9 => -1), prefs:) do |backend, profile|
        out = Pikuri::Thunderbird::MailSearch.new(backend:, profile:).run('folder' => 'sent').to_s
        assert_match(/id: m3@x$/, out)
        assert_match(/^Thunderbird keeps Gesendet \(alex\.novak@kotiposti\.example\) out of/, out)
      end
    end

    it "doesn't advise including spam" do
      rows = [*FOLDER_ROWS, [12, "#{ALEX}/Junk", 'Junk', -1]]
      with_mailbox(rows:) do |backend, profile|
        out = ids(Pikuri::Thunderbird::MailSearch.new(backend:, profile:), 'junk')
        assert_match(/\AError: .*Spam is never searched: for a spam or junk folder, tell the user to look there/, out)
        assert_match(/For any other folder, tell the user how to include it/, out)
      end
    end

    it 'takes a folder with a bare % in its name, a Trash included' do
      rows = [*FOLDER_ROWS, [12, "#{ALEX}/Sale 50%", 'Sale 50%', 20], [13, "#{ALEX}/Old 50%", 'Old 50%', -1]]
      with_mailbox(messages: 1..12, rows:) do |backend, profile|
        tool = Pikuri::Thunderbird::MailSearch.new(backend:, profile:)
        assert_equal %w[m12@x], ids(tool, 'sale 50%')
        assert_equal %w[m1@x m2@x], ids(tool, 'inbox')
        assert_match(/^Folder: Sale 50%$/, Pikuri::Thunderbird::MailRead.new(backend:).run('message_id' => 'm12@x').to_s)
      end
    end

    it 'blames an empty index, not the folder' do
      with_mailbox(messages: []) do |backend, profile|
        tool = Pikuri::Thunderbird::MailSearch.new(backend:, profile:)
        %w[Rechnungen trash inbox].each { assert_match(/mail index is empty/, ids(tool, _1), _1) }
      end
    end
  end
end
