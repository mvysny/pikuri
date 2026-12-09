# frozen_string_literal: true

# The one type every tool returns: what it accepts, what an error looks like,
# and how the two content shapes cross into ruby_llm.
RSpec.describe Pikuri::Tool::Result do
  def tool(execute)
    Pikuri::Tool.new(name: 'probe', description: 'd',
                     parameters: Pikuri::Tool::Parameters.build { |p| p.required_string :text, 't' },
                     execute: execute)
  end

  describe '.error' do
    it 'prefixes the message once and echoes it as the display line' do
      result = described_class.error('no such task id: 7')

      assert result.error?
      assert_equal 'Error: no such task id: 7', result.content
      assert_equal 'Error: no such task id: 7', result.summary
    end

    it 'does not double a prefix a refusal composer already added' do
      assert_equal 'Error: already prefixed', described_class.error('Error: already prefixed').content
    end

    it 'keeps a multi-line message whole for the model but takes one line for the display' do
      # A ValidationError reprints the schema; none of that belongs on a status row.
      result = described_class.error("bad arguments\n\nSchema:\n  {...}")

      assert_includes result.content, 'Schema:'
      assert_equal 'Error: bad arguments', result.summary
    end
  end

  describe '.page' do
    def page(lines, start_line: 1, total_lines: lines.length, more: false, byte_capped: false, kind: :text)
      Pikuri::Extractor::Page.new(lines: lines, start_line: start_line, total_lines: total_lines,
                                  more: more, byte_capped: byte_capped, kind: kind)
    end

    it 'renders a cat -n window with a continue trailer' do
      text = %w[alpha beta gamma delta epsilon zeta eta theta iota].join("\n")
      window = Pikuri::Extractor.extract_paged(StringIO.new(text), offset: 3, limit: 2)
      result = described_class.page(window)

      assert_equal "     3\tgamma\n     4\tdelta\n\n(Showing lines 3-4 of 9. Use offset=5 to continue.)",
                   result.content
      assert_equal 'Read 2 lines', result.summary
    end

    it 'names the document in the end trailer and in the past-the-end error' do
      assert_includes described_class.page(page(%w[a b]), name: 'attachment').content,
                      '(End of attachment - total 2 lines)'
      assert_equal 'Error: offset 9 is beyond end of attachment (2 lines total)',
                   described_class.page(page([], start_line: 9, total_lines: 2), name: 'attachment').content
    end

    it 'reports the byte cap when the total is unknown' do
      result = described_class.page(page(%w[a b], total_lines: nil, more: true, byte_capped: true))

      assert_includes result.content, '(Output capped at 50 KB. Showing lines 1-2. Use offset=3 to continue.)'
    end

    it 'answers the empty note for an empty document' do
      assert_equal '(Empty file)', described_class.page(page([])).content
      assert_equal '(nothing indexed)', described_class.page(page([]), empty_note: '(nothing indexed)').content
    end

    it 'words a PDF as one, and an empty PDF as likely scanned' do
      result = described_class.page(page(['--- Page 1 ---', 'x'], kind: :pdf))

      assert_includes result.content, '(End of PDF - total 2 lines)'
      assert_equal 'Read 2 PDF lines', result.summary
      assert_includes described_class.page(page([], kind: :pdf), empty_note: '(unused)').content, 'scanned image'
    end
  end

  describe 'validation' do
    it 'refuses content that is not a String' do
      err = assert_raises(ArgumentError) { described_class.new(content: 42, summary: 'x') }
      assert_includes err.message, 'Integer'
    end

    it 'refuses a multi-line summary' do
      assert_raises(ArgumentError) { described_class.new(content: 'x', summary: "two\nlines") }
    end
  end

  describe 'extra' do
    it 'defaults to an empty Hash, so a tool that writes none needs no change' do
      assert_equal({}, described_class.new(content: 'x', summary: 'x').extra)
    end

    it 'keeps a deep-frozen copy, so nobody downstream changes what gets exported' do
      handoff = { 'uri' => +'mailto:a@b.c' }
      result = described_class.new(content: 'x', summary: 'x', extra: { 'handoff' => handoff, 'n' => [1, 2.5] })
      handoff['uri'] << '?subject=changed'

      assert_equal({ 'handoff' => { 'uri' => 'mailto:a@b.c' }, 'n' => [1, 2.5] }, result.extra)
      assert result.extra.frozen?
      assert result.extra['handoff'].frozen?
      assert result.extra['handoff']['uri'].frozen?
      assert result.extra['n'].frozen?
    end

    it 'refuses a Symbol key, which a reload would hand back as a String' do
      err = assert_raises(ArgumentError) do
        described_class.new(content: 'x', summary: 'x', extra: { 'outer' => { handoff: 'mailto:a@b.c' } })
      end
      assert_includes err.message, 'extra["outer"] key :handoff'
    end

    it 'refuses a value JSON would not hand back unchanged' do
      [Time.now, :mailto, Float::NAN, Float::INFINITY].each do |value|
        assert_raises(ArgumentError) { described_class.new(content: 'x', summary: 'x', extra: { 'v' => value }) }
      end
      assert_raises(ArgumentError) { described_class.new(content: 'x', summary: 'x', extra: [1]) }
    end

    it 'survives #with, which re-runs the checks' do
      result = described_class.new(content: 'x', summary: 'x', extra: { 'k' => 'v' })

      assert_equal({ 'k' => 'v' }, result.with(content: 'y').extra)
    end
  end

  describe 'an attachment observation' do
    let(:image) { Pikuri::Attachment.new(mime: 'image/png', filename: 'shot.png', bytes: 'png') }

    it 'reports itself as one, and answers the note for to_s' do
      result = described_class.new(content: 'Read image: shot.png', attachments: [image], summary: 'Read image')

      assert result.attachment?
      refute result.error?
      assert_equal 'Read image: shot.png', result.to_s
    end

    it 'crosses into ruby_llm as a [text, *attachments] Array' do
      # The Result cannot pass ruby_llm's is_a? test, so the wrapper unwraps
      # exactly this case — and only this case.
      wrapper = tool(->(text:) { described_class.new(content: 'note', attachments: [image], summary: text) })
                .to_ruby_llm_tool.new

      note, wire = wrapper.execute(text: 'ignored')

      assert_equal 'note', note
      assert_kind_of RubyLLM::Attachment, wire
      assert_equal ['png', 'shot.png'], [wire.content, wire.filename]
    end

    it 'refuses extra beside attachments, which the Array would carry to no one' do
      err = assert_raises(ArgumentError) do
        described_class.new(content: 'note', attachments: [image], summary: 'x', extra: { 'k' => 'v' })
      end
      assert_includes err.message, 'beside attachments'
    end

    it 'refuses a RubyLLM::Attachment, which may still be backed by a path or a URL' do
      raw = RubyLLM::Attachment.new(StringIO.new('png'), filename: 'shot.png')

      assert_raises(ArgumentError) { described_class.new(content: 'x', attachments: [raw], summary: 'x') }
    end

    it 'keeps the Result for text, so the authored summary reaches the listeners' do
      wrapper = tool(->(text:) { described_class.new(content: text, summary: 'Returned 3 rows') })
                .to_ruby_llm_tool.new
      out = wrapper.execute(text: 'body')

      assert_kind_of described_class, out
      assert_equal 'Returned 3 rows', out.summary
      assert_equal 'body', out.to_s
    end
  end

  describe 'Tool#run normalization' do
    it 'wraps a bare String from a third-party tool, with the mechanical summary' do
      out = tool(->(text:) { text }).run('text' => "a\nb\nc")

      assert_kind_of described_class, out
      assert_equal 'Returned 3 lines', out.summary
    end

    it 'passes a Result through untouched' do
      out = tool(->(text:) { described_class.new(content: text, summary: 'Counted 1 thing') }).run('text' => 'x')

      assert_equal 'Counted 1 thing', out.summary
    end

    it 'raises on a return that is neither — a bug in tool code, not an observation' do
      assert_raises(ArgumentError) { tool(->(text:) { [text] }).run('text' => 'x') }
    end
  end
end
