# frozen_string_literal: true

module Pikuri
  module Thunderbird
    # Where an outbound tool's draft goes. This one opens it in the machine's
    # Thunderbird, where the user sends or adds it:
    #
    #   handoff = Handoff.new(profile:)
    #   handoff.mail(Handoff::Mail.new(to: ['a@x.com'], body: 'Hi'))   # a compose window; => {}
    #   handoff.mail(Handoff::Mail.new(to:, body:, from:, thread: ids))  # a reply, a staged .eml
    #   handoff.event(Handoff::Event.new(title: 'Dentist', start: Time.now + 3600))  # the import wizard
    #
    # A host offering the draft somewhere else passes {Extension} an object
    # answering the same three methods: a phone's page, say, drawing a button
    # that opens the draft in the phone's own Mail. Its {#opens_thunderbird?}
    # picks the tools' descriptions and results, so the model is never told a
    # Thunderbird window opened; what its +mail+ and +event+ return rides the
    # call's result as +extra+ (+D_message_extra+), for the host to draw the
    # button from, live and replayed. Wherever it offers the draft, the user
    # must see all of it before it leaves: {OUTBOUND_LEGS} grades the tools
    # +:human_reviewed+ on that. And it builds what it offers through the
    # format's builder here, {ThunderbirdDesktop::MailtoUri} or {ThunderbirdDesktop::IcsEvent}, since a draft's text
    # is not escaped for any format, and that escaping is the injection
    # defense. Only a {ThunderbirdDesktop::Error} comes back to the model as an
    # +Error:+; anything else a host's raises is a bug, and propagates. See
    # +D_thunderbird_handoff+.
    #
    # == Why a reply is a staged draft, not a +mailto:+
    #
    # A +mailto:+ threads too, but opens from the default identity whichever
    # account the mail reached, and in an HTML compose window its +> + lines go
    # out as literal text. An +X-Unsent+ +.eml+ ({ThunderbirdDesktop::ReplyDraft}) opens from the
    # identity its +From+ names, in the plain-text editor, which sends the quote
    # as a quote (thunderbird_desktop's
    # +design/thunderbird.md+ § "Hand-off mechanics").
    class Handoff
      # A mail to open as a draft: a new one, or a reply when +thread+ names
      # the mail it answers. Its recipients, subject and the model's text
      # passed {ComposeGuard}; a reply's quote is the original's, as in any
      # mail app's reply; and +thread+ keeps only what
      # {ThunderbirdDesktop::ReplyDraft.references} lets through, whoever builds it. None of it
      # is escaped for a format.
      #
      # @!attribute [r] to
      #   @return [Array<String>] recipient addresses; empty, and the user types one
      # @!attribute [r] body
      #   @return [String] plain text; a reply's ends with the quote
      # @!attribute [r] from
      #   @return [ThunderbirdDesktop::Accounts::Identity, nil] the identity a reply leaves from; nil
      #     leaves it to the mail app
      # @!attribute [r] cc
      #   @return [Array<String>]
      # @!attribute [r] bcc
      #   @return [Array<String>] a new mail's only
      # @!attribute [r] subject
      #   @return [String, nil]
      # @!attribute [r] thread
      #   @return [Array<String>] Message-IDs without brackets, oldest first, the
      #     answered mail's last; empty for a new mail
      Mail = Data.define(:to, :body, :from, :cc, :bcc, :subject, :thread) do
        # @return [Handoff::Mail]
        def initialize(to:, body:, from: nil, cc: [], bcc: [], subject: nil, thread: [])
          super(to:, body:, from:, cc:, bcc:, subject:, thread: ThunderbirdDesktop::ReplyDraft.references(thread))
        end

        # @return [Boolean] whether it answers a mail
        def reply? = !thread.empty?
      end

      # An event to add to a calendar the user picks. Its text is the model's
      # own, unvetted and unescaped: a newline in +description+ is a newline,
      # which in a hand-built +.ics+ would let it inject an +ATTENDEE+ or a
      # second +VEVENT+. {ThunderbirdDesktop::IcsEvent} escapes it.
      #
      # @!attribute [r] title
      #   @return [String]
      # @!attribute [r] start
      #   @return [Time] its instant, or for an all-day event its first day
      # @!attribute [r] finish
      #   @return [Time, nil] its end, or an all-day event's last day; nil is an
      #     hour after +start+, or that one day
      # @!attribute [r] all_day
      #   @return [Boolean]
      # @!attribute [r] location
      #   @return [String, nil]
      # @!attribute [r] description
      #   @return [String, nil]
      Event = Data.define(:title, :start, :finish, :all_day, :location, :description) do
        # @return [Handoff::Event]
        def initialize(title:, start:, finish: nil, all_day: false, location: nil, description: nil)
          super
        end
      end

      # @return [String] the folder a draft's file is staged in
      OUTBOX_NAME = 'pikuri-outbox'

      # @param profile [ThunderbirdDesktop::Profile] of the Thunderbird that opens the drafts;
      #   a reply's +.eml+ and an event's +.ics+ are staged for it ({ThunderbirdDesktop::Outbox})
      #   until pikuri exits
      # @param drafts [ThunderbirdDesktop::Drafts, nil] test seam, a +FakeDrafts+ there; nil opens
      #   them in Thunderbird
      # @return [Handoff]
      def initialize(profile:, drafts: nil)
        @profile = profile
        @drafts = drafts
      end

      # @return [Boolean] true: the draft opens in a Thunderbird window on this
      #   machine; a host's answers false when it offers it elsewhere
      def opens_thunderbird? = true

      # Opens a new mail's +mailto:+ ({ThunderbirdDesktop::MailtoUri}) in a compose window, or a
      # reply's staged +.eml+ ({ThunderbirdDesktop::ReplyDraft}) as a draft from its +from+.
      #
      # @param draft [Handoff::Mail]
      # @return [Hash{String => Object}] nothing for the result's +extra+
      # @raise [ThunderbirdDesktop::InvalidAddress] when a recipient isn't one bare address
      # @raise [ThunderbirdDesktop::Launcher::Error] when Thunderbird can't be started
      # @raise [ThunderbirdDesktop::Outbox::Error] when a reply's file can't be written
      def mail(draft)
        if draft.reply?
          # In place of a ThunderbirdDesktop::Reply, whose fields a draft shares: only
          # the vetted recipients and subject are left of the one it came from.
          drafts.reply(draft, body: draft.body)
        else
          drafts.mail(to: draft.to, cc: draft.cc, bcc: draft.bcc, subject: draft.subject, body: draft.body)
        end
        {}
      end

      # Opens the event's staged +.ics+ ({ThunderbirdDesktop::IcsEvent}) in Thunderbird's import
      # wizard, where the user picks the calendar.
      #
      # @param draft [Handoff::Event]
      # @return [Hash{String => Object}] nothing for the result's +extra+
      # @raise [ThunderbirdDesktop::Launcher::Error] when Thunderbird can't be started
      # @raise [ThunderbirdDesktop::Outbox::Error] when the event's file can't be written
      def event(draft)
        drafts.event(**draft.to_h)
        {}
      end

      private

      # @return [ThunderbirdDesktop::Drafts] made for the first draft
      def drafts
        @drafts ||= ThunderbirdDesktop::Drafts.new(profile: @profile, outbox: OUTBOX_NAME)
                                              .tap { Pikuri::Finalizers.register(_1) }
      end
    end
  end
end
