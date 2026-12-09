# frozen_string_literal: true

module Pikuri
  class Tool
    # What every {Pikuri::Tool} returns: the observation the model reads, plus
    # the one-line status a chrome renders in its place.
    #
    #   hits = cascade.search(query, max_results: max_results)
    #   Tool::Result.new(content: render_markdown(hits),
    #                    summary: "Returned #{hits.size} search results")
    #
    #   #  → WebSearch(rails 8 credentials)
    #   #      Returned 23 search results
    #
    # A recoverable failure is a {.error} — the +"Error: ..."+ observation the
    # LLM reacts to, with the message as its own display line:
    #
    #   return Tool::Result.error("offset must be >= 1, got #{offset}") if offset < 1
    #
    # == Text or an attachment, and the one rule for choosing
    #
    # +content+ is always the text the model reads. +attachments+ is non-empty
    # only when the observation **is** the attached bytes — the image
    # {Pikuri::Workspace::Read} answers for a PNG, with +content+ a short note:
    #
    #   image = Pikuri::Attachment.new(mime: mime, filename: resolved.basename.to_s, bytes: bytes)
    #   note = "Read image: #{path} (#{bytes.bytesize} bytes, #{mime})"
    #   Tool::Result.new(content: note, attachments: [image], summary: Pikuri::Tool.one_line(note))
    #
    # The test is not "does this tool touch a file" but "is there anything to
    # read here besides the attached bytes"; a PDF is text (extracted, paged,
    # counted), a PNG is not.
    #
    # An attachment's display line is *derived* rather than authored
    # ({Pikuri::Tool.describe_content} answers +"Returned image/png, 27.1 kB"+),
    # because mime and size are the only structure there is — so pass any
    # +summary+ you like and expect the derived one to win. That falls out of
    # how the value crosses into ruby_llm: {Pikuri::Tool#to_ruby_llm_tool}'s
    # wrapper hands an attachment Result over as a +[content, *attachments]+
    # Array, the one shape ruby_llm sends as a multimodal tool message, and its
    # +after_tool_result+ callback then sees that Array, not this Result. Text
    # takes the other branch: ruby_llm receives this +Result+, stores {#to_s},
    # and the listeners get {#summary} verbatim.
    #
    # == The two rules a summary obeys
    #
    # **Structural, never excerpted** — counts, sizes, exit codes; never the
    # first line of the page that was fetched. The user reads this line as
    # *status*, and those bytes are attacker-authorable.
    #
    # **Summaries are code** — computed by the tool's programmer from what the
    # tool counted, never from model output and never from a substring of
    # +content+. A narrated +Saved successfully+ over a failed write is exactly
    # what a prompt injection aims for.
    #
    # == +extra+: the host's own data
    #
    # A Hash the host reads and pikuri never does: no provider sees it, no
    # chrome renders it, and its keys are whoever writes them. It rides
    # {Agent::Event::ToolResult#extra} live and {Agent::History::Message#extra}
    # into an export, so a host draws from one value live and on replay:
    #
    #   uri = MailtoUri.build(to: verdict.to, subject: verdict.subject, body: verdict.body)
    #   Tool::Result.new(content: CHECKLIST, summary: 'Handed to Thunderbird',
    #                    extra: { 'handoff' => uri })   # a host draws a button from it
    #
    # The rules it obeys, beside the summary's:
    #
    # - **Code, never model output**, like a summary: filled from what the
    #   tool checked, never from the model's text or a substring of +content+.
    # - **Not for the model**: what the model must see goes in +content+.
    # - **Small**: every export saves it; bytes belong in +content+ or
    #   +attachments+.
    # - **JSON, String keys**: checked here, so it reads the same after a
    #   reload as live; a Symbol key would come back a String.
    # - **Text only**: an attachment observation reaches +after_tool_result+
    #   as the Array above, not this Result, so its +extra+ would vanish;
    #   refused here rather than dropped there.
    #
    # Why a Hash nobody in pikuri reads: +design/decisions.md+
    # +D_message_extra+.
    #
    # Immutable.
    Result = Data.define(:content, :summary, :attachments, :extra) do
      # The observation for a failure the LLM can act on — a bad argument, an
      # HTTP 4xx, a refused path. Bugs in pikuri's own code keep raising.
      #
      #   Tool::Result.error('no such task id: 7').content   # => "Error: no such task id: 7"
      #
      # The message doubles as the display line: an error *is* its own status,
      # which is the one place echoing the content is right. Only its **first
      # line** does, though — a {Parameters::ValidationError} reprints the whole
      # schema for the model to fix, and none of that belongs on a status row.
      #
      # @param message [String] what went wrong, without the +"Error: "+ prefix
      #   (already prefixed is fine — it is not doubled). May be multi-line; the
      #   model gets all of it.
      # @return [Result]
      def self.error(message)
        text = message.to_s
        text = "Error: #{text}" unless text.start_with?('Error:')
        new(content: text, summary: Tool.one_line(text.lines.first))
      end

      # The observation for one {Pikuri::Extractor::Page} window — what every
      # line-paged reader answers, so they all share the trailer the model
      # learns to page by:
      #
      #   page = Pikuri::Extractor.extract_paged(StringIO.new(text), offset: 3, limit: 2)
      #   Tool::Result.page(page).content
      #   # =>      3	gamma
      #   #         4	delta
      #   #
      #   #    (Showing lines 3-4 of 9. Use offset=5 to continue.)
      #
      # A +:pdf+ page words itself as one (+"Showing PDF lines"+, +"End of
      # PDF"+), and an empty one answers the scanned-image hint over
      # +empty_note+. An +offset+ past the end is an {.error}.
      #
      # @param page [Pikuri::Extractor::Page] the window to render.
      # @param name [String] what the document is called in the end-of-document
      #   trailer and the past-the-end error, e.g. +"file"+, +"attachment"+.
      # @param empty_note [String] the whole observation for an empty document.
      # @return [Result] summary +"Read 214 lines"+ / +"Read 3 PDF lines"+ for a
      #   rendered window.
      def self.page(page, name: 'file', empty_note: "(Empty #{name})")
        pdf = page.kind == :pdf
        what = pdf ? 'PDF' : name
        if page.lines.empty?
          if page.total_lines.zero?
            note = pdf ? '(PDF has no extractable text; likely scanned image content)' : empty_note
            return new(content: note, summary: Tool.one_line(note))
          end

          return error("offset #{page.start_line} is beyond end of #{what} (#{page.total_lines} lines total)")
        end

        lines = pdf ? 'PDF lines' : 'lines'
        last = page.start_line + page.lines.length - 1
        body = page.lines.each_with_index.map { |line, i| format("%6d\t%s", i + page.start_line, line) }.join("\n")
        trailer =
          if page.byte_capped
            "(Output capped at #{Extractor::PAGE_MAX_BYTES / 1024} KB. Showing #{lines} " \
              "#{page.start_line}-#{last}. Use offset=#{last + 1} to continue.)"
          elsif page.more
            total = page.total_lines ? " of #{page.total_lines}" : ''
            "(Showing #{lines} #{page.start_line}-#{last}#{total}. Use offset=#{last + 1} to continue.)"
          else
            "(End of #{what} - total #{page.total_lines} lines)"
          end

        new(content: "#{body}\n\n#{trailer}",
            summary: "Read #{Tool.pluralize(page.lines.length, pdf ? 'PDF line' : 'line')}")
      end

      # @param content [String] the text the model reads; for an attachment
      #   observation, the note beside the bytes.
      # @param summary [String] the display line; see the two rules above.
      # @param attachments [Array<Pikuri::Attachment>] the bytes the
      #   observation *is*; see +== Text or an attachment+ above.
      # @param extra [Hash{String => Object}] the host's own data; see
      #   +== extra+ above. Kept as a deep-frozen copy, since the event and the
      #   export share it and a listener changing it would change the export.
      # @raise [ArgumentError] if +content+ is not a String, an attachment is
      #   not a {Pikuri::Attachment}, +summary+ is not a single-line String,
      #   +extra+ is not JSON with String keys, or +extra+ rides beside
      #   attachments — all programmer errors in tool code, so they raise
      #   rather than degrade.
      def initialize(content:, summary:, attachments: [], extra: {})
        raise ArgumentError, "content must be a String, got #{content.class}" unless content.is_a?(String)
        unless attachments.all?(Pikuri::Attachment)
          raise ArgumentError, "attachments must be Pikuri::Attachments, got #{attachments.map(&:class)}"
        end
        raise ArgumentError, "summary must be a String, got #{summary.class}" unless summary.is_a?(String)
        raise ArgumentError, "summary must be one line, got #{summary.inspect}" if summary.include?("\n")
        raise ArgumentError, "extra must be a Hash, got #{extra.class}" unless extra.is_a?(Hash)
        unless attachments.empty? || extra.empty?
          raise ArgumentError, 'extra cannot ride beside attachments: ruby_llm hands the listeners ' \
                               'an attachment observation without its Result'
        end

        super(content: content, summary: summary, attachments: attachments.dup.freeze,
              extra: Result.frozen_json(extra, 'extra'))
      end

      # A deep-frozen copy of +value+, refusing anything JSON would not hand
      # back unchanged.
      #
      #   Result.frozen_json({ 'n' => [1, 'a'] }, 'extra')   # => {"n"=>[1, "a"]}, frozen throughout
      #   Result.frozen_json({ n: 1 }, 'extra')              # ArgumentError: extra key :n must be a String
      #
      # @param value [Object] the JSON value to copy.
      # @param where [String] its path, for the error.
      # @return [Hash, Array, String, Integer, Float, Boolean, nil] the frozen copy.
      # @raise [ArgumentError] on a non-String key, a non-finite Float, or a
      #   value that is not a JSON type.
      def self.frozen_json(value, where)
        case value
        when String then value.frozen? ? value : value.dup.freeze
        when Integer, true, false, nil then value
        when Float
          raise ArgumentError, "#{where} must be a finite number, got #{value}" unless value.finite?

          value
        when Array then value.each_with_index.map { |v, i| frozen_json(v, "#{where}[#{i}]") }.freeze
        when Hash
          value.to_h do |k, v|
            raise ArgumentError, "#{where} key #{k.inspect} must be a String" unless k.is_a?(String)

            [k, frozen_json(v, "#{where}[#{k.inspect}]")]
          end.freeze
        else
          raise ArgumentError, "#{where} must be JSON (a String, number, Boolean, nil, Array or Hash), " \
                               "got #{value.class}"
        end
      end

      # Whether the observation carries attached bytes — what decides which
      # value crosses into ruby_llm.
      #
      # @return [Boolean]
      def attachment? = !attachments.empty?

      # @return [Boolean] whether this is a recoverable failure, i.e. an
      #   observation the LLM should try to correct rather than build on.
      def error? = content.start_with?('Error:')

      # @return [String] {#content} — what ruby_llm stores for a text tool
      #   message.
      def to_s = content
    end
  end
end
