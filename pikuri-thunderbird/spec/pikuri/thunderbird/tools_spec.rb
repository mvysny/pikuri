# frozen_string_literal: true

require 'tmpdir'
require 'sqlite3'

describe 'pikuri-thunderbird tools' do
  def make_gloda(dir)
    path = File.join(dir, 'global-messages-db.sqlite')
    db = SQLite3::Database.new(path)
    db.execute_batch(<<~SQL)
      CREATE TABLE messagesText_content(docid INTEGER PRIMARY KEY, c0body, c1subject, c2attachmentNames, c3author, c4recipients);
      CREATE TABLE messages(id INTEGER PRIMARY KEY, folderID INTEGER, date INTEGER, headerMessageID TEXT, deleted INTEGER, jsonAttributes TEXT);
      CREATE TABLE folderLocations(id INTEGER PRIMARY KEY, folderURI TEXT, dirtyStatus INTEGER, name TEXT, indexingPriority INTEGER);
      CREATE TABLE attributeDefinitions(id INTEGER PRIMARY KEY, attributeType INTEGER, extensionName TEXT, name TEXT, parameter BLOB);
      INSERT INTO attributeDefinitions VALUES (51,0,'built-in','attachmentInfos',NULL);
      INSERT INTO folderLocations VALUES (1,'imap://x/INBOX',0,'INBOX',50);
      INSERT INTO messagesText_content VALUES (1,'Please find the invoice attached.','Invoice 2024','invoice.pdf','Alice <a@acme.com>','me@example.com');
      INSERT INTO messages VALUES (1,1,#{Time.utc(2026, 3, 1).to_i * 1_000_000},'<a@x>',0,
        '{"51":[["invoice.pdf","application/pdf",84000,"1.2",null,false]]}');
    SQL
    db.close
    path
  end

  def make_calendar(dir)
    path = File.join(dir, 'cache.sqlite')
    db = SQLite3::Database.new(path)
    db.execute_batch(<<~SQL)
      CREATE TABLE cal_events(cal_id TEXT, id TEXT, title TEXT, event_start INTEGER, event_end INTEGER, event_start_tz TEXT, event_end_tz TEXT, flags INTEGER, ical_status TEXT, recurrence_id INTEGER);
      CREATE TABLE cal_properties(item_id TEXT, key TEXT, value TEXT);
      CREATE TABLE cal_attendees(item_id TEXT, recurrence_id INTEGER, recurrence_id_tz TEXT, cal_id TEXT, icalString TEXT);
      CREATE TABLE cal_recurrence(item_id TEXT, cal_id TEXT, icalString TEXT);
      INSERT INTO cal_events VALUES ('c','e1','Team standup',#{Time.utc(2026, 5, 1, 7, 0).to_i * 1_000_000},#{(Time.utc(2026, 5, 1, 7, 0).to_i + 1800) * 1_000_000},'Europe/Helsinki','Europe/Helsinki',262,'CONFIRMED',NULL);
      INSERT INTO cal_properties VALUES ('e1','LOCATION','Zoom');
      INSERT INTO cal_properties VALUES ('e1','DESCRIPTION','daily sync');
      INSERT INTO cal_attendees VALUES ('e1',NULL,NULL,'c','ATTENDEE;CN=Bob;PARTSTAT=ACCEPTED:mailto:bob@example.com');
    SQL
    db.close
    path
  end

  # @return [String] what pikuri logged during the block
  def logged
    previous = Pikuri.log_io
    Pikuri.log_io = StringIO.new
    yield
    Pikuri.log_io.string
  ensure
    Pikuri.log_io = previous
  end

  def gloda(dir) = Pikuri::Thunderbird::Gloda.new(gloda_path: make_gloda(dir), cache_dir: File.join(dir, 'gc'))
  def mail(g) = Pikuri::Thunderbird::Gloda::Mail.new(gloda: g)
  def profile(dir) = Pikuri::Thunderbird::Profile.new(dir: dir, variant: :override)
  def calendar(dir, dbs = nil)
    Pikuri::Thunderbird::Calendar.new(calendar_dbs: dbs || [make_calendar(dir)], cache_dir: File.join(dir, 'cc'))
  end

  describe 'thunderbird_mail_search' do
    it 'renders ranked hits with a usable id, and Errors on a bad date' do
      Dir.mktmpdir do |dir|
        g = gloda(dir)
        tool = Pikuri::Thunderbird::MailSearch.new(backend: mail(g), profile: profile(dir))
        out = tool.run('query' => 'invoice').to_s
        assert_match(/1 match/, out)
        assert_match(/id: <a@x>/, out)
        assert_match(/Invoice 2024/, out)

        assert_match(/No matching mail/, tool.run('query' => 'zzzznope').to_s)
        assert_match(/Error: bad date/, tool.run('query' => 'invoice', 'after' => 'not-a-date').to_s)
        g.close
      end
    end

    it 'searches by filters alone with no query (newest-first listing)' do
      Dir.mktmpdir do |dir|
        g = gloda(dir)
        tool = Pikuri::Thunderbird::MailSearch.new(backend: mail(g), profile: profile(dir))
        out = tool.run('from' => 'acme.com').to_s
        assert_match(/1 match/, out)
        assert_match(/Invoice 2024/, out)
        assert_match(/No mail matched those filters/, tool.run('from' => 'nobody@nowhere').to_s)
        g.close
      end
    end

    it 'says a listing is newest first, and gives the before= that continues it without skipping a mail' do
      Dir.mktmpdir do |dir|
        g = gloda(dir)
        db = SQLite3::Database.new(File.join(dir, 'global-messages-db.sqlite'))
        # Two in one minute, so a before= cut to the minute would lose <c@x>.
        { 2 => ['<b@x>', 40], 3 => ['<c@x>', 20] }.each do |id, (message_id, sec)|
          db.execute('INSERT INTO messagesText_content VALUES (?,?,?,NULL,?,?)',
                     [id, 'Body', "Mail #{id}", 'Bob <b@acme.com>', 'me@example.com'])
          db.execute('INSERT INTO messages VALUES (?,1,?,?,0,NULL)',
                     [id, Time.utc(2026, 3, 2, 10, 32, sec).to_i * 1_000_000, message_id])
        end
        db.close
        tool = Pikuri::Thunderbird::MailSearch.new(backend: mail(g), profile: profile(dir))
        ids = ->(out) { out.scan(/^  id: (.+)$/).flatten }

        first = tool.run('folder' => 'INBOX', 'limit' => 1).to_s
        assert_match(/\ANewest 1 matches \(newest first\) — more exist/, first)
        assert_equal ['<b@x>'], ids.call(first)

        older = tool.run('folder' => 'INBOX', 'limit' => 2, 'before' => first[/before="([^"]+)"/, 1]).to_s
        assert_equal ['<b@x>', '<c@x>'], ids.call(older)

        rest = tool.run('folder' => 'INBOX', 'before' => older[/before="([^"]+)"/, 1]).to_s
        assert_match(/\A2 matches \(newest first, all shown\):/, rest)
        assert_equal ['<c@x>', '<a@x>'], ids.call(rest)

        ranked = tool.run('query' => 'mail invoice', 'limit' => 1).to_s
        assert_match(/\ATop 1 matches \(best first\)/, ranked)
        refute_match(/before=/, ranked)
        g.close
      end
    end

    describe 'the unsearched Trash' do
      # An IMAP account whose Trash is named for its server, and Local Folders.
      def write_accounts(dir)
        File.write(File.join(dir, 'prefs.js'), <<~JS)
          user_pref("mail.server.server1.type", "imap");
          user_pref("mail.server.server1.hostname", "imap.example.com");
          user_pref("mail.server.server1.userName", "alex@novak.example");
          user_pref("mail.server.server1.name", "Work");
          user_pref("mail.server.server1.trash_folder_name", "Bin/Deleted Items");
          user_pref("mail.server.server2.type", "none");
          user_pref("mail.server.server2.hostname", "Local Folders");
          user_pref("mail.server.server2.userName", "nobody");
          user_pref("mail.server.server2.name", "Local Folders");
          user_pref("mail.server.server2.directory-rel", "[ProfD]Mail/Local Folders");
        JS
      end

      # Yields the tool, and a lambda running SQL on the live Gloda file.
      def with_trash(priority:)
        Dir.mktmpdir do |dir|
          write_accounts(dir)
          g = gloda(dir)
          sql = lambda do |text|
            db = SQLite3::Database.new(File.join(dir, 'global-messages-db.sqlite'))
            db.execute_batch(text)
            db.close
          end
          sql.call(<<~SQL)
            INSERT INTO folderLocations VALUES (2,'imap://alex%40novak.example@imap.example.com/Bin/Deleted Items',0,'Deleted Items',#{priority});
            INSERT INTO folderLocations VALUES (3,'imap://alex%40novak.example@imap.example.com/Junk',0,'Junk',-1);
            INSERT INTO folderLocations VALUES (4,'mailbox://nobody@Local%20Folders/Trash',0,'Trash',-1);
            INSERT INTO folderLocations VALUES (5,'imap://gone@old.example/Trash',0,'Trash',-1);
          SQL
          yield Pikuri::Thunderbird::MailSearch.new(backend: mail(g), profile: profile(dir)), sql, dir
          g.close
        end
      end

      it 'is named after the hits and on an empty result, but not Junk, an empty local Trash or a removed account' do
        with_trash(priority: -1) do |tool|
          [tool.run('query' => 'invoice').to_s, tool.run('query' => 'zzzznope').to_s].each do |out|
            assert_match(/\n\nNot searched: the Trash of Work\. .*Global Search results"\.\z/, out)
          end
        end
      end

      it 'goes unmentioned as soon as the user has it indexed' do
        with_trash(priority: -1) do |tool, sql|
          assert_match(/Not searched/, tool.run('query' => 'invoice').to_s)
          sql.call('UPDATE folderLocations SET indexingPriority = 20 WHERE id = 2')
          refute_match(/Not searched/, tool.run('query' => 'invoice').to_s)
        end
      end

      it 'is named for Local Folders once something was deleted there' do
        with_trash(priority: 20) do |tool, _sql, dir|
          FileUtils.mkdir_p(File.join(dir, 'Mail', 'Local Folders'))
          File.write(File.join(dir, 'Mail', 'Local Folders', 'Trash'), "From - x\r\n")
          assert_match(/the Trash of Local Folders\./, tool.run('query' => 'invoice').to_s)
        end
      end
    end

    it 'refuses a match-everything call with no query and no filter' do
      Dir.mktmpdir do |dir|
        g = gloda(dir)
        tool = Pikuri::Thunderbird::MailSearch.new(backend: mail(g), profile: profile(dir))
        assert_match(/Error: give at least one/, tool.run({}).to_s)
        assert_match(/Error: give at least one/, tool.run('query' => '  ', 'from' => '').to_s)
        g.close
      end
    end

    it 'flags a full page as having more, and affirms completeness otherwise' do
      Dir.mktmpdir do |dir|
        path = File.join(dir, 'global-messages-db.sqlite')
        db = SQLite3::Database.new(path)
        db.execute_batch(<<~SQL)
          CREATE TABLE messagesText_content(docid INTEGER PRIMARY KEY, c0body, c1subject, c2attachmentNames, c3author, c4recipients);
          CREATE TABLE messages(id INTEGER PRIMARY KEY, folderID INTEGER, date INTEGER, headerMessageID TEXT, deleted INTEGER);
          CREATE TABLE folderLocations(id INTEGER PRIMARY KEY, folderURI TEXT, dirtyStatus INTEGER, name TEXT, indexingPriority INTEGER);
          INSERT INTO folderLocations VALUES (1,'imap://x/INBOX',0,'INBOX',50);
          INSERT INTO messagesText_content VALUES (1,'invoice one','Invoice 1','','a@x','me@x');
          INSERT INTO messages VALUES (1,1,#{Time.utc(2026, 3, 1).to_i * 1_000_000},'<m1@x>',0);
          INSERT INTO messagesText_content VALUES (2,'invoice two','Invoice 2','','b@x','me@x');
          INSERT INTO messages VALUES (2,1,#{Time.utc(2026, 3, 2).to_i * 1_000_000},'<m2@x>',0);
        SQL
        db.close
        g = Pikuri::Thunderbird::Gloda.new(gloda_path: path, cache_dir: File.join(dir, 'gc'))
        tool = Pikuri::Thunderbird::MailSearch.new(backend: mail(g), profile: profile(dir))

        capped = tool.run('query' => 'invoice', 'limit' => 1).to_s
        assert_match(/more exist/, capped)
        assert_match(/raise limit/, capped)

        assert_match(/all shown/, tool.run('query' => 'invoice', 'limit' => 10).to_s)
        g.close
      end
    end

    it 'logs what the index holds when it finds nothing, and not what was searched for' do
      Dir.mktmpdir do |dir|
        g = gloda(dir)
        tool = Pikuri::Thunderbird::MailSearch.new(backend: mail(g), profile: profile(dir))
        assert_empty logged { tool.run('query' => 'invoice') }

        log = logged { tool.run('query' => 'zzzznope', 'folder' => 'Secret', 'from' => '') }
        assert_match(/INFO.*a mail search \(query, folder\) found nothing in #{Regexp.escape(dir)}, whose index holds /, log)
        assert_includes log, '1 message, 1 of them with their text, in 1 folder, 0 of them never indexed; ' \
                             "newest message: #{Time.utc(2026, 3, 1).getlocal.strftime('%Y-%m-%d')}"
        refute_match(/zzzznope|Secret|INBOX|An empty index/, log)
        g.close
      end
    end

    it 'Errors, and warns in the log, naming the setting when the index holds no mail at all' do
      Dir.mktmpdir do |dir|
        g = gloda(dir)
        db = SQLite3::Database.new(File.join(dir, 'global-messages-db.sqlite'))
        db.execute_batch('DELETE FROM messages; DELETE FROM messagesText_content; DELETE FROM folderLocations;')
        db.close
        out = nil
        log = logged do
          out = Pikuri::Thunderbird::MailSearch.new(backend: mail(g), profile: profile(dir)).run('from' => 'alice').to_s
        end
        assert_match(/\AError: Thunderbird's mail index is empty.*Turn on search across all email accounts/, out)
        assert_match(/WARN.*0 messages, .* in 0 folders, .*newest message: none\. An empty index: .*by default on Fedora/, log)
        g.close
      end
    end

    it 'Errors with the busy text while Thunderbird writes and no copy exists yet' do
      Dir.mktmpdir do |dir|
        g = gloda(dir)
        File.write(File.join(dir, 'global-messages-db.sqlite-journal'), '')
        out = Pikuri::Thunderbird::MailSearch.new(backend: mail(g), profile: profile(dir)).run('query' => 'invoice').to_s
        assert_equal "Error: #{Pikuri::Thunderbird::DatabaseSnapshot::BUSY}", out
        g.close
      end
    end
  end

  describe 'the display line' do
    it 'counts the hits and never carries a subject line' do
      Dir.mktmpdir do |dir|
        g = gloda(dir)
        tool = Pikuri::Thunderbird::MailSearch.new(backend: mail(g), profile: profile(dir))

        result = tool.run('query' => 'invoice')

        assert_equal 'Found 1 message', result.summary
        refute_includes result.summary, 'Invoice 2024'
        # Every parameter is optional, so the generic no-required default applies.
        assert_equal 'query=invoice', tool.describe_call('query' => 'invoice')
        assert_equal 'ThunderbirdMailSearch', tool.display_name
        assert_equal 'Found 0 messages', tool.run('query' => 'zzzznope').summary
        g.close
      end
    end

    it 'reports a read message by size, since a subject is whatever the sender wrote' do
      Dir.mktmpdir do |dir|
        g = gloda(dir)
        result = Pikuri::Thunderbird::MailRead.new(backend: mail(g)).run('message_id' => '<a@x>')

        assert_match(/\ARead \d+(\.\d+)? (B|kB|MB)\z/, result.summary)
        g.close
      end
    end
  end

  describe 'thunderbird_mail_read' do
    it 'returns the full message and Errors on unknown id' do
      Dir.mktmpdir do |dir|
        g = gloda(dir)
        tool = Pikuri::Thunderbird::MailRead.new(backend: mail(g))
        out = tool.run('message_id' => '<a@x>').to_s
        assert_match(/Subject: Invoice 2024/, out)
        assert_match(/invoice attached/, out)
        assert_match(%r{Attachments:\n  1\. invoice\.pdf \(application/pdf, [\d.]+ kB\)}, out)
        assert_match(/Error: no message/, tool.run('message_id' => '<nope@x>').to_s)
        g.close
      end
    end

    it "says a body may be cut off once it reaches Gloda's 20 KB per part, and only then" do
      Dir.mktmpdir do |dir|
        path = make_gloda(dir)
        db = SQLite3::Database.new(path)
        db.execute("INSERT INTO messagesText_content VALUES (2,?,'Rules','','a@x','me@x')", ['x' * (20 * 1024)])
        db.execute("INSERT INTO messages VALUES (2,1,0,'<rules@x>',0,'{}')")
        db.close
        g = Pikuri::Thunderbird::Gloda.new(gloda_path: path, cache_dir: File.join(dir, 'gc'))
        tool = Pikuri::Thunderbird::MailRead.new(backend: mail(g))

        assert tool.run('message_id' => '<rules@x>').to_s.end_with?("x\n\n#{Pikuri::Thunderbird::MailRead::CUT_NOTE}")
        refute_includes tool.run('message_id' => '<a@x>').to_s, 'may continue past this point'
        g.close
      end
    end

    it 'truncates a long body on a character boundary, so the result stays valid UTF-8' do
      Dir.mktmpdir do |dir|
        path = make_gloda(dir)
        db = SQLite3::Database.new(path)
        # 'a' first puts every 2-byte 'ä' on an odd offset: a byte cut at 40 KB tears one.
        db.execute("INSERT INTO messagesText_content VALUES (2,?,'Pitkä','','a@x','me@x')", ["a#{'ä' * 30_000}"])
        db.execute("INSERT INTO messages VALUES (2,1,0,'<long@x>',0,'{}')")
        db.close
        g = Pikuri::Thunderbird::Gloda.new(gloda_path: path, cache_dir: File.join(dir, 'gc'))

        out = Pikuri::Thunderbird::MailRead.new(backend: mail(g)).run('message_id' => '<long@x>').to_s

        assert out.valid_encoding?
        assert_includes out, "ää\n\n… [truncated; message longer than 40 KB] …"
        g.close
      end
    end
  end

  describe 'thunderbird_calendar_search' do
    it 'lists matching events' do
      Dir.mktmpdir do |dir|
        c = calendar(dir)
        tool = Pikuri::Thunderbird::CalendarSearch.new(backend: c)
        out = tool.run('query' => 'standup').to_s
        assert_match(/Team standup/, out)
        assert_match(/id: e1/, out)
        assert_match(/where: Zoom/, out)
        c.close
      end
    end

    it 'lists events by date range alone with no query' do
      Dir.mktmpdir do |dir|
        c = calendar(dir)
        tool = Pikuri::Thunderbird::CalendarSearch.new(backend: c)
        out = tool.run('after' => '2026-05-01', 'before' => '2026-05-01').to_s
        assert_match(/Team standup/, out)
        assert_match(/No events found in that date range/,
                     tool.run('after' => '2030-01-01', 'before' => '2030-01-01').to_s)
        c.close
      end
    end

    it 'refuses a match-everything call with no query and no date range' do
      Dir.mktmpdir do |dir|
        c = calendar(dir)
        tool = Pikuri::Thunderbird::CalendarSearch.new(backend: c)
        assert_match(/Error: give a query and\/or a date range/, tool.run({}).to_s)
        c.close
      end
    end

    it 'flags a full page as having more, and affirms completeness otherwise' do
      Dir.mktmpdir do |dir|
        path = File.join(dir, 'cache.sqlite')
        db = SQLite3::Database.new(path)
        s1 = Time.utc(2026, 5, 1, 7, 0).to_i * 1_000_000
        s2 = Time.utc(2026, 5, 2, 7, 0).to_i * 1_000_000
        db.execute_batch(<<~SQL)
          CREATE TABLE cal_events(cal_id TEXT, id TEXT, title TEXT, event_start INTEGER, event_end INTEGER, event_start_tz TEXT, event_end_tz TEXT, flags INTEGER, ical_status TEXT, recurrence_id INTEGER);
          CREATE TABLE cal_properties(item_id TEXT, key TEXT, value TEXT);
          CREATE TABLE cal_attendees(item_id TEXT, recurrence_id INTEGER, recurrence_id_tz TEXT, cal_id TEXT, icalString TEXT);
          CREATE TABLE cal_recurrence(item_id TEXT, cal_id TEXT, icalString TEXT);
          INSERT INTO cal_events VALUES ('c','e1','Team standup',#{s1},#{s1 + 1_800_000_000},'UTC','UTC',0,'CONFIRMED',NULL);
          INSERT INTO cal_events VALUES ('c','e2','Daily standup',#{s2},#{s2 + 1_800_000_000},'UTC','UTC',0,'CONFIRMED',NULL);
        SQL
        db.close
        c = Pikuri::Thunderbird::Calendar.new(calendar_dbs: [path], cache_dir: File.join(dir, 'cc'))
        tool = Pikuri::Thunderbird::CalendarSearch.new(backend: c)

        capped = tool.run('query' => 'standup', 'limit' => 1).to_s
        assert_match(/more exist/, capped)
        assert_match(/raise limit/, capped)

        assert_match(/all shown/, tool.run('query' => 'standup', 'limit' => 10).to_s)
        c.close
      end
    end

    it 'guides the user to enable Offline Support when nothing is cached' do
      Dir.mktmpdir do |dir|
        c = calendar(dir, []) # no calendar stores on disk
        tool = Pikuri::Thunderbird::CalendarSearch.new(backend: c)
        assert_match(/Offline Support/, tool.run('query' => 'anything').to_s)
        c.close
      end
    end
  end

  describe 'thunderbird_calendar_read' do
    it 'returns event detail and Errors on unknown id' do
      Dir.mktmpdir do |dir|
        c = calendar(dir)
        tool = Pikuri::Thunderbird::CalendarRead.new(backend: c)
        out = tool.run('event_id' => 'e1').to_s
        assert_match(/Title: Team standup/, out)
        assert_match(/Where: Zoom/, out)
        assert_match(/daily sync/, out)
        assert_match(/Error: no event/, tool.run('event_id' => 'nope').to_s)
        c.close
      end
    end
  end
end
