# frozen_string_literal: true

require 'time'
require 'tzinfo'

module Pikuri
  module Thunderbird
    # Shared presentation helpers turning backend records into the compact,
    # LLM-facing text the tools emit. Kept out of {ThunderbirdDesktop::Gloda}/{ThunderbirdDesktop::Calendar} so those
    # stay pure data accessors (raw {Time}s + tz strings), and out of the
    # tool classes so mail/calendar render dates identically.
    module DateHelpers
      LOGGER = Pikuri.logger_for('Thunderbird::DateHelpers')

      # Human "when" for a calendar event, on a Helsinki machine:
      #
      #   2026-12-08 08:30–09:15 +02:00                                       # set in Europe/Helsinki
      #   2026-12-01 11:00–11:45 +02:00 (event's own zone UTC: 09:00–09:45)   # set in UTC
      #   2026-12-24 – 2026-12-26                                             # all-day
      #
      # A timed event reads on the machine's clock with its offset, plus its
      # own zone's clock when that one differs. An all-day event is a date or
      # a date range, honoring the iCal exclusive DTEND.
      #
      # @param event [Hash] a {ThunderbirdDesktop::Calendar} record (+:start+, +:end+, +:all_day+,
      #   +:start_tz+).
      # @return [String]
      def self.when_label(event)
        return '(no date)' unless event[:start]

        event[:all_day] ? all_day_label(event) : timed_label(event)
      end

      # @param time [Time, nil]
      # @return [String] +"YYYY-MM-DD HH:MM"+ (local), or +"?"+.
      def self.short_datetime(time)
        time ? time.getlocal.strftime('%Y-%m-%d %H:%M') : '?'
      end

      # @return [String]
      def self.all_day_label(event)
        start_date = event[:start].strftime('%Y-%m-%d')
        return start_date unless event[:end]

        last = (event[:end] - 86_400).strftime('%Y-%m-%d') # DTEND is exclusive
        last == start_date ? start_date : "#{start_date} – #{last}"
      end
      private_class_method :all_day_label

      # @return [String]
      def self.timed_label(event)
        start, finish = event.values_at(:start, :end).map { |t| t&.getlocal }
        tz = event[:start_tz].to_s
        own_start, own_end = event.values_at(:start, :end).map { |t| t && in_zone(t, tz) }
        label = "#{span(start, finish)} #{start.strftime('%:z')}"
        return label if own_start.nil? || own_start.utc_offset == start.utc_offset

        "#{label} (event's own zone #{tz}: #{span(own_start, own_end, start.to_date)})"
      end
      private_class_method :timed_label

      #   span(nine, nine_45)                          # => "2026-12-01 09:00–09:45"
      #   span(nine, nine_45, Date.new(2026, 12, 1))   # => "09:00–09:45"
      #   span(eleven_pm, one_am)                      # => "2026-12-01 23:00 – 2026-12-02 01:00"
      #
      # @param start [Time] on the clock to print.
      # @param finish [Time, nil] on the same clock.
      # @param day [Date, nil] the date the reader already has, left out of
      #   +start+.
      # @return [String]
      def self.span(start, finish, day = nil)
        from = start.strftime(start.to_date == day ? '%H:%M' : '%Y-%m-%d %H:%M')
        return from unless finish
        return "#{from}–#{finish.strftime('%H:%M')}" if finish.to_date == start.to_date

        "#{from} – #{finish.strftime('%Y-%m-%d %H:%M')}"
      end
      private_class_method :span

      # @param time [Time]
      # @param tz [String] a Thunderbird +event_start_tz+: an Olson name,
      #   +UTC+, a fixed +GMT±HHMM+, or +floating+.
      # @return [Time, nil] +time+ on +tz+'s clock; +nil+ for +floating+,
      #   which has no clock of its own, or a zone TZInfo doesn't know.
      def self.in_zone(time, tz)
        case tz
        when '', 'floating' then nil
        when 'UTC', 'Z' then time.getutc
        when /\AGMT([+-]\d{2})(\d{2})\z/ then time.getlocal("#{Regexp.last_match(1)}:#{Regexp.last_match(2)}")
        else TZInfo::Timezone.get(tz).to_local(time)
        end
      rescue TZInfo::InvalidTimezoneIdentifier
        LOGGER.warn("not showing the event's own clock: unknown time zone #{tz}")
        nil
      end
      private_class_method :in_zone

      # @return [Regexp] a bare +YYYY-MM-DD+ with no time component.
      DATE_ONLY = /\A\d{4}-\d{2}-\d{2}\z/

      # Inclusive *lower* bound for a date range. A bare date means the start
      # of that day (local midnight) — the natural "on or after this date".
      #
      # @param str [String, nil]
      # @return [Time, nil]
      # @raise [ArgumentError] on an unparseable non-blank string.
      def self.parse_after(str) = parse_time(str)

      # Inclusive *upper* bound. A bare date means the *end* of that day
      # (23:59:59 local), so "on or before 2026-07-15" includes everything
      # that happens ON the 15th — and a same-day +after=before=<date>+
      # window spans the whole day, not the single midnight instant. An
      # explicit datetime (with a time component) is used verbatim.
      #
      # @param str [String, nil]
      # @return [Time, nil]
      # @raise [ArgumentError] on an unparseable non-blank string.
      def self.parse_before(str)
        t = parse_time(str)
        return nil if t.nil?

        str.to_s.strip.match?(DATE_ONLY) ? t + 86_399 : t
      end

      # Parse a user/LLM-supplied date or datetime string to a {Time}. Use
      # {.parse_after}/{.parse_before} for range bounds — they give a bare
      # date the right inclusive edge.
      #
      # @param str [String, nil]
      # @return [Time, nil] +nil+ when +str+ is blank.
      # @raise [ArgumentError] on an unparseable non-blank string.
      def self.parse_time(str)
        return nil if str.nil? || str.to_s.strip.empty?

        Time.parse(str.to_s)
      end
    end
  end
end
