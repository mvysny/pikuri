# frozen_string_literal: true

require 'stringio'

module Pikuri
  module Thunderbird
    # The +thunderbird_mail_attachment_read+ tool — the text of one attachment,
    # line-paged like +read+. The model picks it by the number
    # +thunderbird_mail_read+ listed it under:
    #
    #   thunderbird_mail_read(message_id: "<a@x>")
    #   #   Attachments:
    #   #     1. invoice.pdf (application/pdf, 1.4 MB)
    #   thunderbird_mail_attachment_read(message_id: "<a@x>", attachment: "1")
    #   #        1	--- Page 1 ---
    #   #        2	Invoice no. 4711 …
    #
    # A forwarded mail (+message/rfc822+) reads as its headers, numbered
    # attachment list and text ({ForwardedMail}), and the handle takes a path
    # into it: +"2.1"+ is forward 2's first attachment, +"2.1.1"+ one level
    # further when that is a forward too.
    #
    # Both tools number Gloda's +attachmentInfos+ list ({ThunderbirdDesktop::Mailbox::AttachmentInfo}), so
    # the first number means the same thing in each; past it, {ForwardedMail}
    # numbers the list it shows. {ThunderbirdDesktop::Mailbox#attachment} finds
    # the bytes, and says why it can't; the {Pikuri::Extractor} registry turns
    # them into text, so which formats read depends on what the host
    # registered (pikuri-pdf, pikuri-workshop's office extractors; an HTML attachment renders
    # as Markdown only when the host requires pikuri-html, and is raw markup otherwise).
    #
    # A PNG, JPEG, GIF or WebP comes back as the picture itself, for a
    # vision model to see (a text-only one gets a note instead; see
    # {Pikuri::Tool#to_ruby_llm_tool}). Refused up front: encrypted parts,
    # links to online files, and detached stubs. Inbound-only, with the
    # same legs as +thunderbird_mail_read+: an attachment is untrusted the same
    # way a body is.
    #
    # Sharing: +P_shared_locked+ — the {ThunderbirdDesktop::Mailbox} backend locks.
    class MailAttachmentRead < Pikuri::Tool
      # @return [Integer] default +limit+, the shared page default.
      DEFAULT_LIMIT = Pikuri::Extractor::PAGE_DEFAULT_LIMIT

      # @return [String] opencode-shape description.
      DESCRIPTION = <<~DESC
        Read the text of one attachment of a local Thunderbird message, with line numbers.

        Usage:
        - Pass the message id and the attachment's number, both as the `thunderbird_mail_read` tool listed them.
        - PDFs and other documents come back as extracted text; PDFs carry `--- Page N ---` markers you can cite.
        - Use `offset` and `limit` to page; when the response ends in `Use offset=N to continue`, call again with that offset.
        - A forwarded email comes back as its headers, numbered attachment list and text; read one of its attachments by the number listed there, e.g. "2.1".
        - A PNG, JPEG, GIF or WebP image comes back as the picture itself, which needs a vision-capable model to see.
        - Encrypted attachments can't be read here.
      DESC

      # @param backend [ThunderbirdDesktop::Mailbox]
      # @return [MailAttachmentRead]
      def initialize(backend:)
        super(
          name: 'thunderbird_mail_attachment_read',
          description: DESCRIPTION,
          parameters: Parameters.build { |p|
            p.required_string :message_id,
                              'The message id from the `thunderbird_mail_search` tool, e.g. "<CAF..@mail.example.com>".'
            p.required_string :attachment,
                              'The attachment number as listed, a string: "2" from the `thunderbird_mail_read` tool, ' \
                              'or "2.1" from a forwarded email\'s own list.'
            p.optional_integer :offset, 'Line number to start reading from (1-indexed). Defaults to 1, e.g. 200.'
            p.optional_integer :limit, "Maximum number of lines to read. Defaults to #{DEFAULT_LIMIT}, e.g. 500."
          },
          execute: lambda { |message_id:, attachment:, offset: 1, limit: DEFAULT_LIMIT|
            MailAttachmentRead.run_read(backend:, message_id:, attachment:, offset:, limit:)
          },
          trifecta_legs: Pikuri::Thunderbird::INBOUND_LEGS
        )
      end

      # @param backend [ThunderbirdDesktop::Mailbox]
      # @param message_id [String] the search handle.
      # @param attachment [String] the handle: +"3"+, or +"3.1"+ inside
      #   forward 3. A trailing dot, as the listing prints it, is forgiven.
      # @param offset [Integer] 1-indexed start line.
      # @param limit [Integer] max lines.
      # @return [Pikuri::Tool::Result] the paged text (+"Read 120 PDF lines"+),
      #   or {Pikuri::Tool::Result.error}.
      def self.run_read(backend:, message_id:, attachment:, offset:, limit:)
        return Pikuri::Tool::Result.error("offset must be >= 1, got #{offset}") if offset < 1
        return Pikuri::Tool::Result.error("limit must be >= 1, got #{limit}") if limit < 1

        handle = attachment.strip.delete_suffix('.')
        unless handle.match?(/\A[1-9]\d*(?:\.[1-9]\d*)*\z/)
          return Pikuri::Tool::Result.error("attachment must be a number as listed, e.g. \"2\" or \"2.1\"; " \
                                            "got #{attachment.inspect}.")
        end
        found = backend.attachment(message_id, handle) or
          return Pikuri::Tool::Result.error("no message found with id #{message_id.inspect}.")
        # By the bytes, not the type, which was guessed from a sender-chosen file name.
        mime = Pikuri::FileType.detect_mime(found.bytes)
        return image_result(found, mime) if mime&.start_with?('image/')

        bytes, type = found.bytes, found.content_type
        bytes, type = ForwardedMail.render(bytes, handle: found.handle), 'text/plain' if type == 'message/rfc822'
        page = extract(bytes, type, offset:, limit:)
        # A text in no charset the gem can tell comes as raw bytes, and invalid
        # UTF-8 fails the JSON encoding of the whole request.
        page = page.with(lines: page.lines.map(&:scrub))
        Pikuri::Tool::Result.page(page, name: 'attachment')
      rescue ThunderbirdDesktop::NotDownloaded
        Pikuri::Tool::Result.error(MailRead::NOT_DOWNLOADED_NOTE)
      rescue ThunderbirdDesktop::NoSuchAttachment => e
        Pikuri::Tool::Result.error(missing(handle, e))
      rescue ThunderbirdDesktop::NoMessageId, ThunderbirdDesktop::NotStored => e
        Pikuri::Tool::Result.error("#{e.message.delete_suffix('.')}; open it in Thunderbird.")
      rescue ThunderbirdDesktop::EmptyIndex
        Pikuri::Tool::Result.error(MailSearch::EMPTY_INDEX)
      rescue Pikuri::Extractor::Unsupported
        # Text is always supported, so a label of text/* lied.
        format = mime || found.content_type
        format = "binary or UTF-16 (labelled #{format})" if format.start_with?('text/')
        Pikuri::Tool::Result.error("unsupported format #{format}, can't extract text on this host.")
      rescue Pikuri::Extractor::Error => e
        Pikuri::Tool::Result.error(e.message)
      rescue ThunderbirdDesktop::Error => e
        Pikuri::Tool::Result.error(e.message)
      end

      # With the listing the number missed, so the model recovers in one step.
      #
      # @param handle [String]
      # @param error [ThunderbirdDesktop::NoSuchAttachment]
      # @return [String]
      def self.missing(handle, error)
        return error.message if error.attachments.empty?

        within = error.within
        number = handle.split('.').first(within.to_s.split('.').size + 1).join('.')
        return "no attachment #{number}; this message has:\n#{MailRead.attachment_listing(error.attachments)}" unless within

        "no attachment #{number}; attachment #{within} has:\n#{ForwardedMail.listing(error.attachments, within)}"
      end
      private_class_method :missing

      # Gloda's type first, so an office extractor can claim its format by
      # it. On a refusal, sniff the way a local file is: the registry's
      # plain-text arm claims only +text/*+ under a content type, yet calendar
      # invites (+application/ics+), JSON and XML are text too.
      #
      # The retry passes the type sniffed from the bytes, never +nil+: under
      # +nil+ the plain-text arm judges the first 4 KB alone, and a PDF whose
      # head is ASCII dictionaries reaches the model raw on a host without
      # pikuri-pdf.
      #
      # @param bytes [String] the decoded attachment.
      # @param content_type [String] Gloda's content type.
      # @param offset [Integer]
      # @param limit [Integer]
      # @return [Pikuri::Extractor::Page]
      # @raise [Pikuri::Extractor::Unsupported] when the sniff refuses it too.
      # @raise [Pikuri::Extractor::Error] when the claiming extractor fails.
      def self.extract(bytes, content_type, offset:, limit:)
        Pikuri::Extractor.extract_paged(StringIO.new(bytes), content_type:, offset:, limit:)
      rescue Pikuri::Extractor::Unsupported
        Pikuri::Extractor.extract_paged(StringIO.new(bytes), content_type: Pikuri::FileType.detect_mime(bytes),
                                                             offset:, limit:)
      end
      private_class_method :extract

      # The picture as an attachment beside a note; +offset+ and +limit+ don't
      # apply. The note reads:
      #
      #   Read image: cottage.png (398 B, image/png)
      #
      # @param found [ThunderbirdDesktop::Attachment] the image.
      # @param mime [String] sniffed from its bytes, e.g. +"image/png"+.
      # @return [Pikuri::Tool::Result] the image, or an error over
      #   {Pikuri::Attachment::MAX_IMAGE_BYTES}.
      def self.image_result(found, mime)
        bytes = found.bytes
        size = Pikuri::Tool.format_bytes(bytes.bytesize)
        cap = Pikuri::Attachment::MAX_IMAGE_BYTES
        if bytes.bytesize > cap
          return Pikuri::Tool::Result.error("attachment #{found.handle} is an image of #{size}, over the " \
                                            "#{Pikuri::Tool.format_bytes(cap)} that can be shown.")
        end

        name = found.name.gsub(/[[:cntrl:]]/, ' ')
        Pikuri::Tool::Result.new(content: "Read image: #{name} (#{size}, #{mime})",
                                 attachments: [Pikuri::Attachment.new(mime:, filename: name, bytes:)],
                                 summary: "Read image, #{size}")
      end
      private_class_method :image_result
    end
  end
end
