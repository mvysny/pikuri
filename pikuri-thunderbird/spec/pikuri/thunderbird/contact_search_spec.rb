# frozen_string_literal: true

require 'tmpdir'
require 'sqlite3'

describe 'thunderbird_contact_search' do
  Contacts = ThunderbirdDesktop::Gloda::Contacts
  ContactSearch = Pikuri::Thunderbird::ContactSearch

  US = 1_000_000

  # A fixture exercising the real-data shapes the resolver must survive:
  # a bracketed Name <addr>, a bare address (name trailing, no brackets), a
  # literal "undefined" name, a Sent-folder message (the strong signal), a
  # spoofer who mailed *as* the real contact from a different address, and a
  # two-recipient cell. Folder indexingPriority 60 == Sent.
  def make_gloda(dir)
    path = File.join(dir, 'global-messages-db.sqlite')
    db = SQLite3::Database.new(path)
    db.execute_batch(<<~SQL)
      CREATE TABLE messagesText_content(
        docid INTEGER PRIMARY KEY, c0body, c1subject, c2attachmentNames, c3author, c4recipients);
      CREATE TABLE messages(
        id INTEGER PRIMARY KEY, folderID INTEGER, date INTEGER, headerMessageID TEXT, deleted INTEGER);
      CREATE TABLE folderLocations(
        id INTEGER PRIMARY KEY, folderURI TEXT, dirtyStatus INTEGER, name TEXT, indexingPriority INTEGER);
      CREATE TABLE identities(id INTEGER PRIMARY KEY, contactID INTEGER, kind TEXT, value TEXT);
      INSERT INTO folderLocations VALUES (1,'imap://x/INBOX',0,'INBOX',50);
      INSERT INTO folderLocations VALUES (2,'imap://x/Sent',0,'Sent',60);
      INSERT INTO identities VALUES (1,1,'email','martin@vysny.me');
      INSERT INTO identities VALUES (2,2,'email','alice@acme.com');
    SQL
    text = db.prepare('INSERT INTO messagesText_content VALUES (?,?,?,?,?,?)')
    msg  = db.prepare('INSERT INTO messages VALUES (?,?,?,?,?)')
    add = lambda do |id, folder, author, recipients|
      text.execute(id, 'body', 'subj', '', author, recipients)
      msg.execute(id, folder, 1_600_000_000 * US + id, "<m#{id}@x>", 0)
    end

    # Two received from the real Martin (bracketed + bare forms).
    add.call(1, 1, 'Martin Vysny <martin@vysny.me> Martin Vyšný', 'me@example.com')
    add.call(2, 1, 'martin@vysny.me Martin Vyšný', 'me@example.com')
    # One I *sent* to Martin — the Sent-folder signal (recipient is the contact,
    # author is me and must NOT surface for a "martin" query).
    add.call(3, 2, 'me@example.com', 'Martin Vysny <martin@vysny.me>')
    # A spoofer: mailed *as* "Martin Vysny" from a different address, once.
    add.call(4, 1, 'Martin Vysny <evil@phish.example>', 'me@example.com')
    # Bare address, "undefined" name (no brackets).
    add.call(5, 1, 'support@synergi.so undefined', 'me@example.com')
    # Two recipients in one cell (domain query should return both).
    add.call(6, 2, 'me@example.com', 'Alice <alice@acme.com>, Bob <bob@acme.com>')

    [text, msg].each(&:close)
    db.close
    path
  end

  # Yields a Gloda::Contacts resolver over the fixture (the tool + the backend
  # both work through it; the underlying Gloda is closed on the way out).
  def with_contacts
    Dir.mktmpdir do |dir|
      gloda = ThunderbirdDesktop::Gloda.new(gloda_path: make_gloda(dir), cache_dir: File.join(dir, 'cache'))
      begin
        yield Contacts.new(gloda: gloda)
      ensure
        gloda.close
      end
    end
  end

  it 'renders ranked Name <addr> candidates with a familiarity signal' do
    with_contacts do |contacts|
      out = ContactSearch.new(backend: contacts).run('query' => 'martin').to_s
      assert_match(/contacts \(best first\)/, out)
      assert_match(/Martin Vysny <martin@vysny\.me>/, out)
      assert_match(/established contact/, out)          # has Sent history
      assert_match(/<evil@phish\.example>/, out)
      assert_match(/verify the address/, out)           # received-only
    end
  end

  it 'reports no match plainly' do
    with_contacts do |contacts|
      assert_match(/No contacts found/, ContactSearch.new(backend: contacts).run('query' => 'zzznobody').to_s)
    end
  end

  it 'Errors, naming the setting, when the index holds no mail at all' do
    Dir.mktmpdir do |dir|
      path = make_gloda(dir)
      SQLite3::Database.new(path) { |db| db.execute('UPDATE messages SET deleted = 1') }
      gloda = ThunderbirdDesktop::Gloda.new(gloda_path: path, cache_dir: File.join(dir, 'cache'))
      begin
        out = ContactSearch.new(backend: Contacts.new(gloda: gloda)).run('query' => 'martin').to_s
        assert_match(/\AError: Thunderbird's mail index is empty.*Turn on search across all email accounts/, out)
      ensure
        gloda.close
      end
    end
  end
end
