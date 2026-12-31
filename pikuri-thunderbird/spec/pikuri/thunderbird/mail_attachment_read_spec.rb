# frozen_string_literal: true

# What the tool makes of an attachment. Finding its bytes, and saying why they
# can't be read, is ThunderbirdDesktop::Mailbox's spec.
describe Pikuri::Thunderbird::MailAttachmentRead do
  JPEG = "\xFF\xD8\xFF\xE0jpeg".b.freeze

  def forwarded
    <<~MSG.gsub("\n", "\r\n")
      From: =?UTF-8?Q?Lea_M=C3=A4kinen?= <lea@example.com>
      To: Tomas <tomas@example.com>
      Cc: ilse@example.com
      Subject: =?UTF-8?Q?Hakemus:_kehitt=C3=A4j=C3=A4?=
      Date: Mon, 9 Nov 2026 22:14:00 +0000
      Message-ID: <inner@x>
      Content-Type: multipart/mixed; boundary="C"

      --C
      Content-Type: multipart/alternative; boundary="D"

      --D
      Content-Type: text/plain; charset=iso-8859-1
      Content-Transfer-Encoding: quoted-printable

      My CV is attached, caf=E9.
      --D
      Content-Type: multipart/related; boundary="E"

      --E
      Content-Type: text/html; charset=utf-8

      <p>My CV is attached.</p><img src="cid:logo@x">
      --E
      Content-Type: image/png
      Content-Disposition: inline; filename="logo.png"
      Content-ID: <logo@x>

      png
      --E--
      --D--
      --C
      Content-Type: application/pdf; name="cv.pdf"
      Content-Disposition: attachment; filename="cv.pdf"

      %PDF-
      --C
      Content-Type: text/plain; name="references.txt"
      Content-Disposition: attachment; filename="references.txt"

      Ask Mira at Lumo.
      --C
      Content-Type: message/rfc822
      Content-Disposition: attachment; filename="Earlier.eml"

      Subject: Portfolio
      Content-Type: multipart/mixed; boundary="F"

      --F
      Content-Type: text/plain

      My portfolio.
      --F
      Content-Type: text/plain; name="portfolio.txt"
      Content-Disposition: attachment; filename="portfolio.txt"

      Two shop sites.
      --F--
      --C--
    MSG
  end

  # Yields the attachment tool and the profile with <att@x>, whose attachments these are.
  def with_tools
    with_reader do |fake, reader|
      fake.mail(id: 'att@x', from: 'Alice <a@example.com>', subject: 'Files', body: 'See attached.', attachments: {
                  'notes.txt' => "line one\ncafé two", 'invite.ics' => "BEGIN:VCALENDAR\nEND:VCALENDAR\n",
                  'blob.bin' => "\x00\x01\x02\x03".b, 'smime.p7m' => 'secret', 'photo.jpg' => JPEG,
                  'ForwardedMessage.eml' => forwarded, 'scan.bin' => '%PDF-'
                })
      yield described_class.new(backend: reader.mail), fake, reader.mail
    end
  end

  def read(tool, attachment, id: 'att@x', **opts)
    tool.run({ 'message_id' => id, 'attachment' => attachment.to_s }.merge(opts.transform_keys(&:to_s)))
  end

  # @return [ThunderbirdDesktop::Attachment]
  def attachment(name, content_type, bytes) = ThunderbirdDesktop::Attachment.new(handle: '1', name:, content_type:, bytes:)

  # @return [MailAttachmentRead] over a mailbox that finds only this attachment.
  def tool_finding(found)
    backend = Object.new
    backend.define_singleton_method(:attachment) { |_id, _handle| found }
    described_class.new(backend:)
  end

  it 'reads a text attachment as a cat -n page' do
    with_tools do |tool|
      result = read(tool, 1)

      assert_equal "     1\tline one\n     2\tcafé two\n\n(End of attachment - total 2 lines)", result.content
      assert_equal 'Read 2 lines', result.summary
    end
  end

  it 'marks the bytes of a text in no charset it can tell, rather than answer invalid UTF-8' do
    content = read(tool_finding(attachment('a.txt', 'text/plain', "K\xF6ln".b)), 1).content

    assert content.valid_encoding?
    assert_includes content, "K\uFFFDln"
  end

  it 'pages with offset and limit' do
    with_tools do |tool|
      assert_equal "     2\tcafé two\n\n(End of attachment - total 2 lines)", read(tool, 1, offset: 2).content
      assert_includes read(tool, 1, limit: 1).content, 'Use offset=2 to continue.'
    end
  end

  it 'reads a calendar invite, also under a non-text content type' do
    with_tools { |tool| assert_includes read(tool, 2).content, "1\tBEGIN:VCALENDAR" }
    invite = attachment('invite.ics', 'application/ics', "BEGIN:VCALENDAR\r\nEND:VCALENDAR\r\n")
    assert_includes read(tool_finding(invite), 1).content, "1\tBEGIN:VCALENDAR"
  end

  it 'names the format the host has no reader for, by its bytes over its declared type' do
    with_tools do |tool|
      assert_equal "Error: unsupported format application/octet-stream, can't extract text on this host.",
                   read(tool, 3).content
      assert_equal "Error: unsupported format application/pdf, can't extract text on this host.", read(tool, 7).content
    end
  end

  it 'blames the content, not the type, for a binary labelled text/*' do
    assert_equal "Error: unsupported format binary or UTF-16 (labelled text/rtf), can't extract text on this host.",
                 read(tool_finding(attachment('a.rtf', 'text/rtf', "\x00\x01\x02".b)), 1).content
  end

  it 'refuses a PDF on a host without a PDF reader, even when its first bytes look like text' do
    with_tools do |tool|
      assert_equal "Error: unsupported format application/pdf, can't extract text on this host.",
                   read(tool, '6.1').content
    end
  end

  it "says why an attachment can't be read" do
    with_tools { |tool| assert_equal 'Error: attachment 4 is encrypted.', read(tool, 4).content }
  end

  it 'answers an image as the picture itself, typed by its bytes' do
    with_tools do |tool|
      result = read(tool, 5)

      assert_equal 'Read image: photo.jpg (8 B, image/jpeg)', result.content
      assert_equal 'Read image, 8 B', result.summary
      assert_equal [Pikuri::Attachment.new(mime: 'image/jpeg', filename: 'photo.jpg', bytes: JPEG)], result.attachments
    end
  end

  it 'refuses an image over the cap, before it reaches the model' do
    big = "\x89PNG\r\n\x1a\n".b + ("\0".b * Pikuri::Attachment::MAX_IMAGE_BYTES)

    result = read(tool_finding(attachment('huge.png', 'image/png', big)), 1)

    assert_equal 'Error: attachment 1 is an image of 5.0 MB, over the 5.0 MB that can be shown.', result.content
    assert_empty result.attachments
  end

  it 'reads a forwarded email as its headers, numbered attachments and text, listing what Gloda would' do
    with_tools do |tool|
      lines = read(tool, 6).content.lines.map { _1.sub(/\A *\d+\t/, '').chomp }

      assert_equal ['Subject: Hakemus: kehittäjä',
                    'From: "Lea Mäkinen" <lea@example.com>',
                    'To: Tomas <tomas@example.com>',
                    'Cc: ilse@example.com',
                    "Date: #{Time.utc(2026, 11, 9, 22, 14).getlocal.strftime('%Y-%m-%d %H:%M')}",
                    'Attachments:',
                    '  6.1. cv.pdf (application/pdf, 5 B)',
                    '  6.2. references.txt (text/plain, 17 B)',
                    '  6.3. Earlier.eml (forwarded email)',
                    '',
                    'My CV is attached, café.'], lines.first(11)
      refute_includes lines.join, 'logo.png' # a cid: image is body, as Gloda has it
    end
  end

  describe 'a path into a forwarded email' do
    it "reads the forward's own attachment, and one a forward deeper" do
      with_tools do |tool|
        assert_includes read(tool, '6.2').content, "1\tAsk Mira at Lumo."
        assert_includes read(tool, '6.3').content, '  6.3.1. portfolio.txt (text/plain, 15 B)'
        assert_includes read(tool, '6.3.1').content, "1\tTwo shop sites."
        assert_includes read(tool, '6.2.').content, "1\tAsk Mira at Lumo." # as the listing prints it
      end
    end

    it 'answers a wrong number with the listing it missed' do
      with_tools do |tool|
        out = read(tool, '6.9').content

        assert out.start_with?('Error: no attachment 6.9; attachment 6 has:')
        assert_includes out, '  6.2. references.txt (text/plain, 17 B)'
        assert_equal 'Error: attachment 1 is not a forwarded email, so it has no attachment 1.1.',
                     read(tool, '1.1').content
      end
    end

    it 'refuses a handle that is not a listed number' do
      with_tools do |tool|
        assert_equal 'Error: attachment must be a number as listed, e.g. "2" or "2.1"; got "first".',
                     read(tool, 'first').content
        assert_includes read(tool, '0').content, 'must be a number as listed'
      end
    end
  end

  it 'answers a wrong number with the listing, so the model recovers in one step' do
    with_tools do |tool|
      out = read(tool, 9).content

      assert out.start_with?('Error: no attachment 9; this message has:')
      assert_includes out, '  1. notes.txt (text/plain, 18 B)'
    end
  end

  it "says so when the message isn't stored offline" do
    with_tools do |tool, fake|
      FileUtils.rm_r(File.join(fake.profile.dir, 'ImapMail'))
      assert_includes read(tool, 1).content, 'no longer stored on this computer; open it in Thunderbird.'
    end
  end

  it 'says to keep the account offline when Thunderbird downloaded only the headers' do
    with_tools do |tool, fake, mail|
      id = fake.mail(from: 'carol@example.com', subject: 'Photos', downloaded: false)
      out = Pikuri::Thunderbird::MailRead.new(backend: mail).run('message_id' => id).content

      assert_includes out, "Attachments: unknown\n"
      assert out.end_with?(Pikuri::Thunderbird::MailRead::NOT_DOWNLOADED_NOTE)
      result = read(tool, 1, id:)
      assert result.error?
      assert_includes result.content, 'Keep messages in all folders for this account on this computer'
    end
  end

  it 'Errors on an unknown message and on a bad window' do
    with_tools do |tool|
      assert_includes read(tool, 1, id: 'nope@x').content, 'no message found'
      assert_includes read(tool, 1, offset: 0).content, 'offset must be >= 1'
    end
  end

  describe 'thunderbird_mail_read listing' do
    it 'numbers the attachments as the reader takes them' do
      with_tools do |_, _, mail|
        out = Pikuri::Thunderbird::MailRead.new(backend: mail).run('message_id' => 'att@x').to_s

        assert_match(%r{^Attachments:\n  1\. notes\.txt \(text/plain, 18 B\)\n  2\. invite\.ics \(text/calendar, }, out)
        assert_includes out, "  6. ForwardedMessage.eml (forwarded email)\n  7. scan.bin"
        assert_includes out, "\n  (A forwarded email's text may also appear in the body below;"
      end
    end

    it 'leaves out a size Gloda does not know, tells an online link, and keeps a name on its line' do
      infos = [['photo.jpg', 'image/jpeg', -1, false], ['cloud.pdf', 'application/pdf', 0, true],
               ["a\n  9. b.pdf", 'application/pdf', 5, false]]
      infos.map! do |name, content_type, size, external|
        ThunderbirdDesktop::Mailbox::AttachmentInfo.new(name:, content_type:, size:, part: '1.2', external:)
      end
      assert_equal <<~TEXT.chomp.gsub(/^/, '  '), Pikuri::Thunderbird::MailRead.attachment_listing(infos)
        1. photo.jpg (image/jpeg)
        2. cloud.pdf (application/pdf, online link, not stored)
        3. a   9. b.pdf (application/pdf, 5 B)
      TEXT
    end
  end
end
