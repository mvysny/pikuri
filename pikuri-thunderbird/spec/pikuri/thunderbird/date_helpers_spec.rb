# frozen_string_literal: true

describe Pikuri::Thunderbird::DateHelpers do
  DateHelpers = Pikuri::Thunderbird::DateHelpers

  describe '.when_label of a timed event' do
    before do
      @old_tz = ENV['TZ']
      ENV['TZ'] = 'Europe/Helsinki'
    end

    after { ENV['TZ'] = @old_tz }

    def label(start, finish, tz)
      DateHelpers.when_label(ThunderbirdDesktop::Calendar::Hit.new(
        id: 'e', calendar: 'Home', title: 'T', start:, finish:, start_tz: tz, finish_tz: tz, all_day: false, recurring: false, location: nil
      ))
    end

    it 'reads an event set in the machine zone on the machine clock alone' do
      assert_equal '2026-12-08 08:30–09:15 +02:00',
                   label(Time.utc(2026, 12, 8, 6, 30), Time.utc(2026, 12, 8, 7, 15), 'Europe/Helsinki')
    end

    it "never labels the machine clock with the event's zone" do
      # "11:00 (UTC)" was read as 11:00 UTC, two hours late.
      assert_equal "2026-12-01 11:00–11:45 +02:00 (event's own zone UTC: 09:00–09:45)",
                   label(Time.utc(2026, 12, 1, 9), Time.utc(2026, 12, 1, 9, 45), 'UTC')
    end

    it "dates the event's own clock when it falls on another day" do
      assert_equal "2026-12-02 03:00–03:45 +02:00 (event's own zone America/New_York: 2026-12-01 20:00–20:45)",
                   label(Time.utc(2026, 12, 2, 1), Time.utc(2026, 12, 2, 1, 45), 'America/New_York')
    end

    it 'reads a fixed GMT offset and an event past midnight' do
      assert_equal "2026-12-01 23:00 – 2026-12-02 01:00 +02:00 (event's own zone GMT+0530: 2026-12-02 02:30–04:30)",
                   label(Time.utc(2026, 12, 1, 21), Time.utc(2026, 12, 1, 23), 'GMT+0530')
    end

    it 'keeps to the machine clock for a zone with no clock of its own, or one it cannot read' do
      %w[floating Nowhere/Atlantis].each do |tz|
        assert_equal '2026-12-01 11:00 +02:00', label(Time.utc(2026, 12, 1, 9), nil, tz)
      end
    end
  end

  describe 'date-range bounds' do
    it 'treats a bare date as the START of the day for the after bound' do
      after = DateHelpers.parse_after('2026-07-15')
      assert_equal 0, after.hour
      assert_equal 0, after.min
    end

    it 'treats a bare date as the END of the day for the before bound' do
      after = DateHelpers.parse_after('2026-07-15')
      before = DateHelpers.parse_before('2026-07-15')
      # same-day window spans the whole day, not the single midnight instant
      assert_equal 86_399, (before - after).to_i
    end

    it 'uses an explicit datetime verbatim (no end-of-day extension)' do
      t = DateHelpers.parse_before('2026-07-15 14:30')
      assert_equal 14, t.hour
      assert_equal 30, t.min
    end

    it 'returns nil for blank bounds' do
      assert_nil DateHelpers.parse_after(nil)
      assert_nil DateHelpers.parse_before('')
    end

    it 'raises on an unparseable date' do
      assert_raises(ArgumentError) { DateHelpers.parse_after('not-a-date') }
    end
  end
end
