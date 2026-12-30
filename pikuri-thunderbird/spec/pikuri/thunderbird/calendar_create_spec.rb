# frozen_string_literal: true

describe Pikuri::Thunderbird::CalendarCreate do
  around do |ex|
    old = ENV['TZ']
    ENV['TZ'] = 'UTC'
    ex.run
    ENV['TZ'] = old
  end

  def tool(drafts = @drafts = ThunderbirdDesktop::Testing::FakeDrafts.new)
    described_class.new(handoff: Pikuri::Thunderbird::Handoff.new(profile: nil, drafts:))
  end

  it 'hands off the event, its times parsed' do
    out = tool.run('title' => 'Dentist', 'start' => '2026-07-20 14:00', 'end' => '2026-07-20 15:30',
                   'location' => 'Room 3', 'description' => 'bring figures').to_s
    assert_equal [ThunderbirdDesktop::Testing::FakeDrafts::OpenedEvent.new(
      title: 'Dentist', start: Time.utc(2026, 7, 20, 14), finish: Time.utc(2026, 7, 20, 15, 30), all_day: false,
      location: 'Room 3', description: 'bring figures'
    )], @drafts.opened
    assert_match(/Nothing has been added yet/, out)
  end

  it 'takes a bare date for an all-day event' do
    tool.run('title' => 'Holiday', 'start' => '2026-07-20', 'all_day' => true)
    event = @drafts.opened.first
    assert_equal [true, Date.new(2026, 7, 20)], [event.all_day, event.start.to_date]
  end

  it 'Errors on an unparseable date and opens nothing' do
    out = tool.run('title' => 'x', 'start' => 'not-a-date').to_s
    assert_empty @drafts.opened
    assert_match(/\AError: bad date/, out)
  end

  it "tells a host's offered event as offered, handing it the parsed times" do
    events = []
    offer = Object.new
    offer.define_singleton_method(:opens_thunderbird?) { false }
    offer.define_singleton_method(:event) { |draft| events << draft and { 'handoff' => 'x' } }
    t = Pikuri::Thunderbird::CalendarCreate.new(handoff: offer)
    refute_match(/Thunderbird|wizard/, t.description)

    result = t.run('title' => 'Dentist', 'start' => '2026-07-20 14:00', 'location' => 'Room 3')
    assert_equal 'Offered to the user', result.summary
    assert_equal({ 'handoff' => 'x' }, result.extra)
    assert_match(/\AOffered the user this event/, result.to_s)
    event = events.first
    assert_equal ['Dentist', Time.utc(2026, 7, 20, 14), nil, false, 'Room 3'],
                 [event.title, event.start, event.finish, event.all_day, event.location]
  end

  it "lets an ArgumentError out of a host's Handoff through, rather than calling it a bad date" do
    offer = Object.new
    offer.define_singleton_method(:opens_thunderbird?) { false }
    offer.define_singleton_method(:event) { |_draft| raise ArgumentError, 'a bug in the host' }
    t = Pikuri::Thunderbird::CalendarCreate.new(handoff: offer)
    assert_raises(ArgumentError) { t.run('title' => 'Dentist', 'start' => '2026-07-20 14:00') }
  end

  it "Errors when the event's file can't be written, and when Thunderbird can't be started" do
    Dir.mktmpdir do |dir|
      drafts = drafts_without_thunderbird(dir)
      assert_match(/\AError: .*not found/, tool(drafts).run('title' => 'x', 'start' => '2026-07-20 14:00').to_s)

      drafts.close
      FileUtils.rm_rf(File.join(dir, 'pikuri-outbox'))
      File.write(File.join(dir, 'pikuri-outbox'), 'a file where the folder should be')
      assert_match(/\AError: couldn't write the draft/, tool(drafts).run('title' => 'x', 'start' => '2026-07-20 14:00').to_s)
    end
  end
end
