# frozen_string_literal: true

describe Pikuri::Thunderbird::CalendarRead do
  def person(name, email, status: nil, role: 'REQ-PARTICIPANT', cutype: 'INDIVIDUAL', organizer: false)
    ThunderbirdDesktop::IcalLine::Attendee.new(name:, email:, status:, role:, cutype:, organizer:)
  end

  # @return [String] an event with these attendees, as the tool words it.
  def read_with(attendees)
    event = ThunderbirdDesktop::Calendar::Event.new(
      id: 'c/e', calendar: 'Work', title: 'All Hands', start: Time.utc(2026, 5, 1, 7), finish: Time.utc(2026, 5, 1, 8), start_tz: 'UTC',
      finish_tz: 'UTC', all_day: false, recurring: false, location: nil, description: nil, status: 'CONFIRMED', attendees:
    )
    backend = Object.new
    backend.define_singleton_method(:read) { |_id| event }
    described_class.new(backend:).run('event_id' => 'c/e').to_s
  end

  it 'renders the organizer + attendees block with RSVP words' do
    out = read_with([person('Ann Boss', 'ann@example.com', organizer: true),
                     person('Vysny, Martin', 'martin@example.com', status: 'ACCEPTED'),
                     person('bob@example.com', 'bob@example.com', status: 'TENTATIVE', role: 'OPT-PARTICIPANT'),
                     person('Room 3', 'room3@example.com', cutype: 'RESOURCE')])
    assert_includes out, <<~TEXT
      Organizer: Ann Boss <ann@example.com>
      Attendees (3):
        - Vysny, Martin <martin@example.com> — accepted
        - bob@example.com — tentative (optional)
        - Room 3 <room3@example.com> — no reply [resource]
    TEXT
  end

  it 'truncates a large attendee list to a per-status tally' do
    out = read_with(Array.new(50) { |i| person("u#{i}@example.com", "u#{i}@example.com", status: 'ACCEPTED') })
    assert_includes out, 'Attendees (50):'
    assert_equal 40, out.lines.count { |l| l.start_with?('  - ') }
    assert_includes out, '… and 10 more (50 accepted)'
  end

  it 'reads the event a search found, and Errors on an unknown id' do
    with_reader do |fake, reader|
      id = fake.event(title: 'Team standup', start: Time.utc(2026, 5, 1, 7), location: 'Zoom', description: 'daily sync',
                      attendees: ['Bob <bob@example.com>'])
      assert_match(/^  id: #{Regexp.escape(id)}$/,
                   Pikuri::Thunderbird::CalendarSearch.new(backend: reader.calendar).run('query' => 'standup').to_s)

      tool = described_class.new(backend: reader.calendar)
      result = tool.run('event_id' => id)
      assert_equal 'Read 1 event', result.summary
      ["Title: Team standup\n", "Calendar: Home\n", "Where: Zoom\n", "Status: CONFIRMED\n", '- Bob <bob@example.com> — accepted', "\n\ndaily sync"]
        .each { |text| assert_includes result.content, text }
      assert_match(/\AError: no event found/, tool.run('event_id' => 'nope').to_s)
    end
  end

  it 'reads the occurrence the search found, not the series\' current one' do
    with_reader do |fake, reader|
      fake.event(title: 'Weekly sync', start: Time.utc(2026, 5, 8, 12), repeats: 'FREQ=WEEKLY')
      found = Pikuri::Thunderbird::CalendarSearch.new(backend: reader.calendar)
                                                 .run('after' => '2026-06-05', 'before' => '2026-06-05').content
      assert_includes described_class.new(backend: reader.calendar).run('event_id' => found[/^  id: (.+)$/, 1]).content,
                      'When: 2026-06-05'
    end
  end

  it 'says that an event repeats, as the search does' do
    with_reader do |fake, reader|
      id = fake.event(title: 'Weekly sync', start: Time.utc(2026, 5, 8, 9), repeats: 'FREQ=WEEKLY')
      assert_includes described_class.new(backend: reader.calendar).run('event_id' => id).content, 'Repeats: yes'
      assert_includes Pikuri::Thunderbird::CalendarSearch.new(backend: reader.calendar).run('query' => 'weekly').content,
                      'repeats: yes'
    end
  end
end
