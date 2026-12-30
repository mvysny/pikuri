# frozen_string_literal: true

describe 'pikuri-thunderbird tools' do
  # Yields a mailbox with one mail in it, its search tool, and that mail's id.
  def with_invoice
    with_reader do |fake, reader|
      id = fake.mail(from: 'Alice <a@acme.com>', subject: 'Invoice 2024', body: 'Please find the invoice attached.',
                     date: Time.utc(2026, 3, 1), attachments: { 'invoice.pdf' => '%PDF-1.7'.ljust(84_000) })
      yield fake, search(fake, reader), id, reader
    end
  end

  def search(fake, reader) = Pikuri::Thunderbird::MailSearch.new(backend: reader.mail, profile: fake.profile)

  describe 'thunderbird_mail_search' do
    it 'renders ranked hits with a usable id, and Errors on a bad date' do
      with_invoice do |_, tool, id|
        out = tool.run('query' => 'invoice').to_s
        assert_match(/1 match/, out)
        assert_match(/^  id: #{Regexp.escape(id)}$/, out)
        assert_match(/Invoice 2024/, out)

        assert_match(/No matching mail/, tool.run('query' => 'zzzznope').to_s)
        assert_match(/Error: bad date/, tool.run('query' => 'invoice', 'after' => 'not-a-date').to_s)
      end
    end

    it 'searches by filters alone with no query (newest-first listing)' do
      with_invoice do |_, tool|
        out = tool.run('from' => 'acme.com').to_s
        assert_match(/1 match/, out)
        assert_match(/Invoice 2024/, out)
        assert_match(/No mail matched those filters/, tool.run('from' => 'nobody@nowhere').to_s)
      end
    end

    it 'says a listing is newest first, and gives the before= that continues it without skipping a mail' do
      with_reader do |fake, reader|
        # Two in one minute, so a before= cut to the minute would lose c@x.
        { 'a@x' => Time.utc(2026, 3, 1), 'b@x' => Time.utc(2026, 3, 2, 10, 32, 40),
          'c@x' => Time.utc(2026, 3, 2, 10, 32, 20) }.each { |id, date| fake.mail(from: 'b@acme.com', subject: 'Mail', id:, date:) }
        tool = search(fake, reader)
        ids = ->(out) { out.scan(/^  id: (.+)$/).flatten }

        first = tool.run('folder' => 'INBOX', 'limit' => 1).to_s
        assert_match(/\ANewest 1 matches \(newest first\) — more exist/, first)
        assert_equal ['b@x'], ids.call(first)

        older = tool.run('folder' => 'INBOX', 'limit' => 2, 'before' => first[/before="([^"]+)"/, 1]).to_s
        assert_equal ['b@x', 'c@x'], ids.call(older)

        rest = tool.run('folder' => 'INBOX', 'before' => older[/before="([^"]+)"/, 1]).to_s
        assert_match(/\A2 matches \(newest first, all shown\):/, rest)
        assert_equal ['c@x', 'a@x'], ids.call(rest)
      end
    end

    it 'flags a full page as having more, and affirms completeness otherwise' do
      with_reader do |fake, reader|
        2.times { |i| fake.mail(from: 'a@acme.com', subject: "Invoice #{i}") }
        tool = search(fake, reader)

        capped = tool.run('query' => 'invoice', 'limit' => 1).to_s
        assert_match(/\ATop 1 matches \(best first\) — more exist/, capped)
        assert_match(/raise limit/, capped)
        refute_match(/before=/, capped)

        assert_match(/all shown/, tool.run('query' => 'invoice', 'limit' => 10).to_s)
      end
    end

    it 'names the unsearched Trash after the hits and on an empty result, until the user has it indexed' do
      with_invoice do |fake, tool|
        [tool.run('query' => 'invoice').to_s, tool.run('query' => 'zzzznope').to_s].each do |out|
          assert_match(/\n\nNot searched: the Trash of me@example\.com\. .*Global Search results"\.\z/, out)
        end
        fake.folder('Trash', searched: true)
        refute_match(/Not searched/, tool.run('query' => 'invoice').to_s)
      end
    end

    it 'refuses a match-everything call with no query and no filter' do
      with_invoice do |_, tool|
        assert_match(/Error: give at least one/, tool.run({}).to_s)
        assert_match(/Error: give at least one/, tool.run('query' => '  ', 'from' => '').to_s)
      end
    end

    it "still answers when the index can't be read for the log line" do
      with_reader do |fake, _|
        backend = Object.new
        backend.define_singleton_method(:search) { |**| raise ThunderbirdDesktop::EmptyIndex }
        backend.define_singleton_method(:stats) do
          raise ThunderbirdDesktop::UnreadableDatabase.new('mail index', Errno::ENOSPC.new)
        end
        out = nil
        log = logged { out = Pikuri::Thunderbird::MailSearch.new(backend:, profile: fake.profile).run('query' => 'x').to_s }
        assert_match(/\AError: Thunderbird's mail index is empty/, out)
        assert_match(/WARN.*can't be counted: .*No space left/, log)
      end
    end

    it 'logs what the index holds when it finds nothing, and not what was searched for' do
      with_invoice do |fake, tool|
        assert_empty logged { tool.run('query' => 'invoice') }

        log = logged { tool.run('query' => 'zzzznope', 'folder' => 'Secret', 'from' => '') }
        assert_match(/INFO.*a mail search \(query, folder\) found nothing in #{Regexp.escape(fake.profile.dir)}, whose index holds /, log)
        assert_includes log, '1 message, 1 of them with their text, in 3 folders, 1 of them never indexed; ' \
                             "newest message: #{Time.utc(2026, 3, 1).getlocal.strftime('%Y-%m-%d')}"
        refute_match(/zzzznope|Secret|INBOX|An empty index/, log)
      end
    end

    it 'Errors, and warns in the log, naming the setting when the index holds no mail at all' do
      with_reader do |fake, reader|
        out = nil
        log = logged { out = search(fake, reader).run('from' => 'alice').to_s }
        assert_match(/\AError: Thunderbird's mail index is empty.*Turn on search across all email accounts/, out)
        assert_match(/WARN.*0 messages, .*newest message: none\. An empty index: .*by default on Fedora/, log)
      end
    end

    it 'Errors with the busy text while Thunderbird writes and no copy exists yet' do
      with_invoice do |fake, tool|
        File.write("#{fake.profile.gloda_path}-journal", '')
        assert_equal "Error: #{ThunderbirdDesktop::Busy.new.message}", tool.run('query' => 'invoice').to_s
      end
    end
  end

  describe 'the display line' do
    it 'counts the hits and never carries a subject line' do
      with_invoice do |_, tool|
        result = tool.run('query' => 'invoice')

        assert_equal 'Found 1 message', result.summary
        refute_includes result.summary, 'Invoice 2024'
        # Every parameter is optional, so the generic no-required default applies.
        assert_equal 'query=invoice', tool.describe_call('query' => 'invoice')
        assert_equal 'ThunderbirdMailSearch', tool.display_name
        assert_equal 'Found 0 messages', tool.run('query' => 'zzzznope').summary
      end
    end

    it 'reports a read message by size, since a subject is whatever the sender wrote' do
      with_invoice do |_, _, id, reader|
        result = Pikuri::Thunderbird::MailRead.new(backend: reader.mail).run('message_id' => id)
        assert_match(/\ARead \d+(\.\d+)? (B|kB|MB)\z/, result.summary)
      end
    end
  end

  describe 'thunderbird_mail_read' do
    # @return [String] a mail with this body, as the tool words it.
    def read_body(body)
      with_reader do |fake, reader|
        id = fake.mail(from: 'a@x.example', subject: 'Rules', body:)
        return Pikuri::Thunderbird::MailRead.new(backend: reader.mail).run('message_id' => id).to_s
      end
    end

    it 'returns the full message and Errors on unknown id' do
      with_invoice do |_, _, id, reader|
        tool = Pikuri::Thunderbird::MailRead.new(backend: reader.mail)
        out = tool.run('message_id' => id).to_s
        assert_match(/Subject: Invoice 2024/, out)
        assert_match(/invoice attached/, out)
        assert_match(%r{Attachments:\n  1\. invoice\.pdf \(application/pdf, [\d.]+ kB\)}, out)
        assert_match(/Error: no message/, tool.run('message_id' => 'nope@x').to_s)
      end
    end

    it "says a body may be cut off once it reaches Gloda's 20 KB per part, and only then" do
      assert read_body('x' * (20 * 1024)).end_with?("x\n\n#{Pikuri::Thunderbird::MailRead::CUT_NOTE}")
      refute_includes read_body('x' * 1024), 'may continue past this point'
    end

    it 'truncates a long body on a character boundary, so the result stays valid UTF-8' do
      # Only a mail of several long parts gets there, as Gloda cuts each at 20 KB. 'a'
      # first puts every 2-byte 'ä' on an odd offset: a byte cut at 40 KB tears one.
      message = ThunderbirdDesktop::Mailbox::Message.new(
        id: 'long@x', date: nil, from: 'a@x', to: 'me@x', subject: 'Pitkä', folder: 'INBOX', folder_uris: [],
        attachments: [], body: "a#{'ä' * 30_000}", downloaded: true
      )
      backend = Object.new
      backend.define_singleton_method(:read) { |_id| message }

      out = Pikuri::Thunderbird::MailRead.new(backend:).run('message_id' => 'long@x').to_s

      assert out.valid_encoding?
      assert_includes out, "ää\n\n… [truncated; message longer than 40 KB] …"
    end
  end

  describe 'thunderbird_calendar_search' do
    # Yields the tool over two events.
    def with_standups
      with_reader do |fake, reader|
        fake.event(title: 'Team standup', start: Time.utc(2026, 5, 1, 12), location: 'Zoom')
        fake.event(title: 'Daily standup', start: Time.utc(2026, 5, 2, 12))
        yield Pikuri::Thunderbird::CalendarSearch.new(backend: reader.calendar)
      end
    end

    it 'lists matching events' do
      with_standups do |tool|
        out = tool.run('query' => 'team').to_s
        assert_match(/\A1 event \(all shown\):\n\nTeam standup\n  when: 2026-05-0.*  \|  where: Zoom  \|  calendar: Home\n  id: \S+\z/, out)
      end
    end

    it 'lists events by date range alone with no query' do
      with_standups do |tool|
        assert_match(/Team standup/, tool.run('after' => '2026-05-01', 'before' => '2026-05-02').to_s)
        assert_match(/No events found in that date range/, tool.run('after' => '2030-01-01', 'before' => '2030-01-01').to_s)
      end
    end

    it 'refuses a match-everything call with no query and no date range' do
      with_standups { |tool| assert_match(%r{Error: give a query and/or a date range}, tool.run({}).to_s) }
    end

    it 'flags a full page as having more, and affirms completeness otherwise' do
      with_standups do |tool|
        capped = tool.run('query' => 'standup', 'limit' => 1)
        assert_match(/more exist/, capped.content)
        assert_match(/raise limit/, capped.content)
        assert_equal 'Found 1 event+', capped.summary

        assert_match(/all shown/, tool.run('query' => 'standup', 'limit' => 10).to_s)
      end
    end

    it 'names the calendars it could not search, whether it found something or not' do
      with_reader do |fake, reader|
        fake.event(title: 'Team standup', start: Time.utc(2026, 5, 1, 12))
        tool = Pikuri::Thunderbird::CalendarSearch.new(backend: reader.calendar)
        refute_match(/Not searched/, tool.run('query' => 'standup').to_s)

        fake.unsearched_calendar('Family')
        %w[standup anything].each do |query|
          assert_match(/\n\nNot searched: Family\. .*Offline Support/, tool.run('query' => query).to_s)
        end
      end
    end

    it 'names a calendar that Thunderbird switched off by itself, and says to switch it on' do
      with_reader do |fake, reader|
        fake.event(title: 'Team standup', start: Time.utc(2026, 5, 1, 12))
        # As Thunderbird writes it after a failed login; the user's own choice is a bare true.
        { 'Work' => '"true"', 'Hobby' => 'true' }.each do |name, disabled|
          File.write(fake.profile.prefs_path, <<~JS, mode: 'a')
            user_pref("calendar.registry.#{name}.name", "#{name}");
            user_pref("calendar.registry.#{name}.type", "caldav");
            user_pref("calendar.registry.#{name}.uri", "https://dav.example.com/#{name}/");
            user_pref("calendar.registry.#{name}.cache.enabled", true);
            user_pref("calendar.registry.#{name}.disabled", #{disabled});
          JS
        end
        tool = Pikuri::Thunderbird::CalendarSearch.new(backend: reader.calendar)
        assert_match(/\n\nNot searched: Work\. .*failed login.*switch the calendar on/, tool.run('query' => 'standup').to_s)
      end
    end

    it 'lists an event that began before the range and is still under way' do
      with_reader do |fake, reader|
        fake.event(title: 'Vacation', start: Time.new(2026, 7, 1), finish: Time.new(2026, 7, 14), all_day: true)
        tool = Pikuri::Thunderbird::CalendarSearch.new(backend: reader.calendar)
        assert_match(/Vacation/, tool.run('after' => '2026-07-10', 'before' => '2026-07-10').to_s)
        assert_match(/No events found/, tool.run('after' => '2026-07-15', 'before' => '2026-07-15').to_s)
      end
    end
  end
end
