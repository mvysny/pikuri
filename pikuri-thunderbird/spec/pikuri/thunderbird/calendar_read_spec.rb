# frozen_string_literal: true

require 'tmpdir'
require 'sqlite3'

describe Pikuri::Thunderbird::CalendarRead do
  EVENT_1 = Time.utc(2026, 5, 1, 7, 0, 0)      # timed, Helsinki
  EVENT_2 = Time.utc(2026, 6, 1, 0, 0, 0)      # all-day (flags bit 8), floating
  EVENT_3 = Time.utc(2026, 5, 15, 10, 0, 0)    # timed, UTC
  EVENT_4 = Time.utc(2026, 5, 8, 9, 0, 0)      # timed, recurring (flags bit 16)

  def make_calendar(dir, name = 'cache.sqlite')
    path = File.join(dir, name)
    db = SQLite3::Database.new(path)
    db.execute_batch(<<~SQL)
      CREATE TABLE cal_events(
        cal_id TEXT, id TEXT, title TEXT,
        event_start INTEGER, event_end INTEGER,
        event_start_tz TEXT, event_end_tz TEXT,
        flags INTEGER, ical_status TEXT, recurrence_id INTEGER);
      CREATE TABLE cal_properties(item_id TEXT, key TEXT, value TEXT);
      CREATE TABLE cal_attendees(item_id TEXT, recurrence_id INTEGER, recurrence_id_tz TEXT, cal_id TEXT, icalString TEXT);
      CREATE TABLE cal_recurrence(item_id TEXT, cal_id TEXT, icalString TEXT);
    SQL
    ev = db.prepare('INSERT INTO cal_events VALUES (?,?,?,?,?,?,?,?,?,?)')
    ev.execute('c1', 'e1', 'Team standup', EVENT_1.to_i * 1_000_000, (EVENT_1.to_i + 1800) * 1_000_000,
               'Europe/Helsinki', 'Europe/Helsinki', 262, 'CONFIRMED', nil)
    ev.execute('c1', 'e2', 'Company Holiday', EVENT_2.to_i * 1_000_000, (EVENT_2.to_i + 86_400) * 1_000_000,
               'floating', 'floating', 8, 'CONFIRMED', nil)
    ev.execute('c1', 'e3', 'Lunch with Bob', EVENT_3.to_i * 1_000_000, (EVENT_3.to_i + 3600) * 1_000_000,
               'UTC', 'UTC', 262, 'CONFIRMED', nil)
    ev.execute('c1', 'e4', 'Weekly sync', EVENT_4.to_i * 1_000_000, (EVENT_4.to_i + 1800) * 1_000_000,
               'UTC', 'UTC', 278, 'CONFIRMED', nil) # 278 = 262 | 16 (HAS_RECURRENCE); master row
    ev.close
    db.execute("INSERT INTO cal_properties VALUES ('e1','LOCATION','Zoom room A')")
    db.execute("INSERT INTO cal_properties VALUES ('e1','DESCRIPTION','daily engineering standup')")
    # e1 attendees exercise the parser: an organizer (CN + EMAIL param), a
    # quoted CN with an interior comma, an OPT-PARTICIPANT, and a plain row
    # whose address lives only in the mailto: value (no CN/EMAIL param).
    att = db.prepare('INSERT INTO cal_attendees VALUES (?,NULL,NULL,?,?)')
    att.execute('e1', 'c1', 'ORGANIZER;CN=Ann Boss;EMAIL=ann@example.com:mailto:ann@example.com')
    att.execute('e1', 'c1', 'ATTENDEE;CN="Vysny, Martin";PARTSTAT=ACCEPTED;ROLE=REQ-PARTICIPANT:mailto:martin@example.com')
    att.execute('e1', 'c1', 'ATTENDEE;PARTSTAT=TENTATIVE;ROLE=OPT-PARTICIPANT;CUTYPE=INDIVIDUAL:mailto:bob@example.com')
    att.close
    db.close
    path
  end

  def with_calendar
    Dir.mktmpdir do |dir|
      cal = ThunderbirdDesktop::Calendar.new(calendar_dbs: [make_calendar(dir)], cache_dir: File.join(dir, 'cache'))
      begin
        yield cal, dir
      ensure
        cal.close
      end
    end
  end

  it 'renders the organizer + attendees block with RSVP words' do
    with_calendar do |cal|
      out = Pikuri::Thunderbird::CalendarRead.run_read(backend: cal, event_id: 'e1').to_s
      assert_includes out, 'Organizer: Ann Boss <ann@example.com>'
      assert_includes out, 'Attendees (2):'
      assert_includes out, '- Vysny, Martin <martin@example.com> — accepted'
      # OPT-PARTICIPANT marked; missing PARTSTAT would read as "no reply".
      assert_includes out, '- bob@example.com — tentative (optional)'
    end
  end

  it 'truncates a large attendee list to a per-status tally' do
    Dir.mktmpdir do |dir|
      path = File.join(dir, 'cache.sqlite')
      db = SQLite3::Database.new(path)
      db.execute_batch(<<~SQL)
        CREATE TABLE cal_events(cal_id TEXT, id TEXT, title TEXT, event_start INTEGER, event_end INTEGER,
          event_start_tz TEXT, event_end_tz TEXT, flags INTEGER, ical_status TEXT, recurrence_id INTEGER);
        CREATE TABLE cal_properties(item_id TEXT, key TEXT, value TEXT);
        CREATE TABLE cal_attendees(item_id TEXT, recurrence_id INTEGER, recurrence_id_tz TEXT, cal_id TEXT, icalString TEXT);
        CREATE TABLE cal_recurrence(item_id TEXT, cal_id TEXT, icalString TEXT);
        INSERT INTO cal_events VALUES
          ('c1','big','All Hands',#{EVENT_1.to_i * 1_000_000},#{(EVENT_1.to_i + 3600) * 1_000_000},'UTC','UTC',262,'CONFIRMED',NULL);
      SQL
      ins = db.prepare('INSERT INTO cal_attendees VALUES (?,NULL,NULL,?,?)')
      50.times { |i| ins.execute('big', 'c1', "ATTENDEE;PARTSTAT=ACCEPTED:mailto:u#{i}@example.com") }
      ins.close
      db.close
      cal = ThunderbirdDesktop::Calendar.new(calendar_dbs: [path], cache_dir: File.join(dir, 'c'))
      begin
        out = Pikuri::Thunderbird::CalendarRead.run_read(backend: cal, event_id: 'big').to_s
        assert_includes out, 'Attendees (50):'
        assert_equal 40, out.lines.count { |l| l.start_with?('  - ') }
        assert_includes out, '… and 10 more (50 accepted)'
      ensure
        cal.close
      end
    end
  end

  it 'says that an event repeats, as the search does' do
    with_calendar do |cal|
      assert_includes described_class.run_read(backend: cal, event_id: 'e4').content, 'Repeats: yes'
      found = Pikuri::Thunderbird::CalendarSearch.run_search(backend: cal, query: 'weekly', after: nil, before: nil, limit: 5)
      assert_includes found.content, 'repeats: yes'
    end
  end
end
