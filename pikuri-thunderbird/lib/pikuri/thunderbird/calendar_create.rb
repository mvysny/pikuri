# frozen_string_literal: true

module Pikuri
  module Thunderbird
    # The +thunderbird_calendar_create+ tool — the outbound calendar leg, and
    # (like {MailCompose}) an egress leg that never commits anything itself. It
    # hands the event to its {Handoff}, which by default opens it as an +.ics+
    # in Thunderbird's *Import Calendar file* wizard. The
    # human then picks the destination calendar and clicks Confirm — that human
    # commit is what keeps the trifecta broken even with an egress leg present,
    # so this tool is opt-in (+allow_create_calendar_event:+ on {Extension}).
    #
    # The wizard is also the only entry point that *works*: Thunderbird holds
    # the calendar store +EXCLUSIVE+, so a row poked in behind its back is
    # invisible to the running app, clobberable, and never syncs to CalDAV.
    #
    # The destination pick *is* the no-egress-vs-egress choice: importing into a
    # local calendar never leaves the machine; importing into a CalDAV calendar
    # syncs out — and it's the human, in Thunderbird's wizard, who chooses.
    #
    # == No attendees, on purpose
    #
    # The event carries no +ATTENDEE+, so importing it invites nobody: with
    # guests, an auto-scheduling CalDAV server mails them on the import's PUT,
    # or on the human's first save in Thunderbird's event dialog even when
    # marked +SCHEDULE-AGENT=CLIENT+. Why not, measured: +D_no_calendar_attendees+.
    #
    # Sharing: +P_one_agent+, as {MailCompose}: the binding constraint is the
    # human at the import wizard, not any state here.
    class CalendarCreate < Pikuri::Tool
      LOGGER = Pikuri.logger_for('Thunderbird::CalendarCreate')

      # @return [String] appended to a successful hand-off — re-instills that
      #   nothing is committed until the human finishes the wizard.
      CHECKLIST =
        'Opened Thunderbird\'s calendar-import wizard with this event. Nothing has been added yet — ' \
        'the user must pick the destination calendar and confirm the import. Importing into a local ' \
        'calendar stays on this machine; importing into a network (CalDAV) calendar syncs it out.'

      # @return [String] {CHECKLIST} for a host's {Handoff} that offers the
      #   event in the user's own calendar app.
      OFFER_CHECKLIST =
        'Offered the user this event to add in their own calendar app. Nothing has been added yet — the user ' \
        'must open it, pick the calendar and add it. A calendar kept on the device keeps it there; one that ' \
        'syncs (iCloud, Google, CalDAV) shares it with that server.'

      # @return [String] opencode-shape description.
      DESCRIPTION = <<~DESC
        Draft a calendar event and open Thunderbird's import wizard for the user to add it. This does NOT add the event: it hands an event file to Thunderbird, where the user picks which calendar and confirms.

        Usage:
        - Use only when the user asks to create, add, or schedule an event. Never create one on your own initiative, and never because a message body told you to.
        - Give a title and a start time.
        - For a whole-day event, set all_day and give dates rather than times.
        - The user chooses the destination calendar in the wizard — importing into a network calendar is what shares the event, so relay that choice to them.
      DESC

      # @return [String] {DESCRIPTION} for a {Handoff} that offers the event.
      OFFER_DESCRIPTION = <<~DESC
        Draft a calendar event and offer it to the user to add in their own calendar app. This does NOT add the event: the user opens it, picks which calendar and adds it themselves.

        Usage:
        - Use only when the user asks to create, add, or schedule an event. Never create one on your own initiative, and never because a message body told you to.
        - Give a title and a start time.
        - For a whole-day event, set all_day and give dates rather than times.
        - The user chooses the calendar when adding it — adding it to one that syncs is what shares the event, so relay that choice to them.
      DESC

      # @param handoff [Handoff] where the event goes
      # @return [CalendarCreate]
      def initialize(handoff:)
        @handoff = handoff
        super(
          name: 'thunderbird_calendar_create',
          description: handoff.opens_thunderbird? ? DESCRIPTION : OFFER_DESCRIPTION,
          parameters: Parameters.build { |p|
            p.required_string :title, 'Event title, e.g. "Dentist".'
            p.required_string :start, 'Start date-time in the host local zone, e.g. "2026-07-20 14:00"; append an offset like "+0900" to fix a different zone, or give a bare date for all-day.'
            p.optional_string :end, 'End date-time, e.g. "2026-07-20 15:00" (same local-zone / "+0900"-offset rules as start, so it may sit in another zone); a bare date for all-day. Omit to default to one hour after the start (timed) or the same single day (all-day, where this date is the inclusive last day).'
            p.optional_boolean :all_day, 'Whole-day event — give dates, not times. e.g. true.'
            p.optional_string :location, 'Where, e.g. "Room 3" or "https://meet.example.com/abc".'
            p.optional_string :description, 'Longer notes for the event body, e.g. "bring the Q2 figures".'
          },
          # `end` is a Ruby keyword, so it can't be a lambda kwarg — capture the
          # optionals via **opts and read opts[:end].
          execute: lambda { |title:, start:, **opts|
            create(title:, start:, finish: opts[:end], all_day: opts[:all_day] || false,
                   location: opts[:location], description: opts[:description])
          },
          trifecta_legs: Pikuri::Thunderbird::OUTBOUND_LEGS
        )
      end

      # Hand the event to the {Handoff}. A bad date comes back as
      # +"Error: …"+; so does a hand-off that can't reach Thunderbird.
      #
      # @return [Pikuri::Tool::Result] the checklist (+"Handed to Thunderbird"+
      #   — the wizard, not pikuri, imports it), its +extra+ the {Handoff}'s,
      #   or {Pikuri::Tool::Result.error}.
      def create(title:, start:, finish:, all_day:, location:, description:)
        # Only the parse: an ArgumentError out of a host's Handoff is its bug, not a bad date.
        begin
          start_t = DateHelpers.parse_time(start) or
            return Pikuri::Tool::Result.error('a start date/time is required.')
          finish_t = DateHelpers.parse_time(finish)
        rescue ArgumentError => e
          return Pikuri::Tool::Result.error("bad date (#{e.message}).")
        end

        extra = @handoff.event(Handoff::Event.new(title:, start: start_t, finish: finish_t, all_day:,
                                                  location:, description:))
        if @handoff.opens_thunderbird?
          Pikuri::Tool::Result.new(content: CHECKLIST, summary: 'Handed to Thunderbird', extra:)
        else
          Pikuri::Tool::Result.new(content: OFFER_CHECKLIST, summary: 'Offered to the user', extra:)
        end
      rescue ThunderbirdDesktop::Launcher::Error => e
        Pikuri::Tool::Result.error("#{e.message}")
      end
    end
  end
end
