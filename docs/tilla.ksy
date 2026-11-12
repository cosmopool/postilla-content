meta:
  id: tilla
  title: Postilla story file (.tilla, decompressed)
  file-extension: tilla
  endian: be
  encoding: UTF-8
doc: |
  One story: metadata, every paragraph in Italian and Portuguese, the spans and the
  narration's sentence times. Shipped gzip-compressed as .tilla.gz; this file describes
  the decompressed bytes. Format and reader rules in TILLA.md.

  Reader rules this file doesn't express: every str is valid UTF-8; it_sents and pt_sents
  have the same number of pairs; it_sent_times is empty or has as many pairs as it_sents,
  and is empty in every paragraph or in none; every span has start <= end <= the text's
  length in UTF-16 units; and no bytes follow the last paragraph.
doc-ref: TILLA.md
seq:
  - id: magic
    contents: TILLA
  - id: version
    type: u1
    valid: 1
  - id: id
    size: 16
    doc: Story UUID, its 32 hex digits as bytes in written order
  - id: title
    type: str_u4
  - id: subtitle
    type: str_u4
  - id: level
    type: u1
    enum: level
    valid:
      in-enum: true
  - id: genre
    type: str_u4
    doc: A genre.id
  - id: work
    type: str_u4
    doc: Work name; empty outside a work
  - id: part
    type: u2
    doc: Part of the work; 0 outside a work
  - id: words
    type: u2
    doc: Italian words in the story
  - id: minutes
    type: u2
    doc: Reading time
  - id: paragraph_count
    type: u2
  - id: paragraphs
    type: paragraph
    repeat: expr
    repeat-expr: paragraph_count
    doc: In reading order; a paragraph's pos is its index here
types:
  str_u4:
    seq:
      - id: len
        type: u4
      - id: value
        type: str
        size: len
  paragraph:
    seq:
      - id: it
        type: str_u4
        doc: Italian text
      - id: pt
        type: str_u4
        doc: Portuguese text
      - id: words
        type: u2
        doc: Italian words in the paragraph
      - id: it_words
        type: spans
        doc: Italian word spans
      - id: it_sents
        type: spans
        doc: Italian sentence spans
      - id: pt_sents
        type: spans
        doc: Portuguese sentence spans
      - id: it_sent_times
        type: times
        doc: When each Italian sentence is spoken in the story's .opus; empty without narration
  spans:
    doc: (start, end) pairs of u16 in UTF-16 units of the paragraph text, end exclusive.
    seq:
      - id: len
        type: u4
        doc: Byte length, a multiple of 4
      - id: pairs
        type: span_list
        size: len
  span_list:
    seq:
      - id: entries
        type: span
        repeat: eos
  span:
    seq:
      - id: start
        type: u2
      - id: end
        type: u2
  times:
    doc: (start_ms, end_ms) pairs of u32, ms from the start of the .opus, end exclusive.
    seq:
      - id: len
        type: u4
        doc: Byte length, a multiple of 8
      - id: pairs
        type: time_list
        size: len
  time_list:
    seq:
      - id: entries
        type: time
        repeat: eos
  time:
    seq:
      - id: start_ms
        type: u4
      - id: end_ms
        type: u4
enums:
  level:
    1: a1
    2: a2
    3: b1
    4: b2
