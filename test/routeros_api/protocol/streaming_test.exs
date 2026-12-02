defmodule RouterosApi.Protocol.StreamingTest do
  use ExUnit.Case, async: true

  alias RouterosApi.Protocol.Streaming

  describe "generate_tag/0" do
    test "generates unique tags" do
      tag1 = Streaming.generate_tag()
      tag2 = Streaming.generate_tag()
      tag3 = Streaming.generate_tag()

      assert tag1 != tag2
      assert tag2 != tag3
      assert String.starts_with?(tag1, "s")
      assert String.starts_with?(tag2, "s")
    end
  end

  describe "add_tag/2" do
    test "appends tag to command" do
      words = ["/interface/monitor-traffic", "=interface=ether1"]
      result = Streaming.add_tag(words, "s123")
      assert result == ["/interface/monitor-traffic", "=interface=ether1", ".tag=s123"]
    end

    test "works with single word command" do
      result = Streaming.add_tag(["/system/resource/print"], "s456")
      assert result == ["/system/resource/print", ".tag=s456"]
    end
  end

  describe "cancel_command/1" do
    test "generates cancel command with tag" do
      result = Streaming.cancel_command("s123")
      assert result == ["/cancel", "=tag=s123"]
    end
  end

  describe "decode_length_from_buffer/1" do
    test "decodes 1-byte length" do
      assert {:ok, 5, "rest"} = Streaming.decode_length_from_buffer(<<5, "rest">>)
      assert {:ok, 127, <<>>} = Streaming.decode_length_from_buffer(<<127>>)
    end

    test "decodes 2-byte length" do
      # 0x80 | (200 >> 8) = 0x80, second byte = 200
      assert {:ok, 200, "rest"} = Streaming.decode_length_from_buffer(<<0x80, 200, "rest">>)

      # Max 2-byte: 16_383 = 0x3FFF -> 0x80 | 0x3F = 0xBF, 0xFF
      assert {:ok, 16_383, <<>>} = Streaming.decode_length_from_buffer(<<0xBF, 0xFF>>)
    end

    test "decodes 3-byte length" do
      # 16_384 = 0x4000 -> 0xC0 | 0x00 = 0xC0, 0x40, 0x00
      assert {:ok, 16_384, <<>>} = Streaming.decode_length_from_buffer(<<0xC0, 0x40, 0x00>>)
    end

    test "returns incomplete for empty buffer" do
      assert :incomplete = Streaming.decode_length_from_buffer(<<>>)
    end

    test "returns incomplete for partial 2-byte length" do
      assert :incomplete = Streaming.decode_length_from_buffer(<<0x80>>)
    end

    test "returns incomplete for partial 3-byte length" do
      assert :incomplete = Streaming.decode_length_from_buffer(<<0xC0, 0x40>>)
    end

    test "returns incomplete for partial 4-byte length" do
      assert :incomplete = Streaming.decode_length_from_buffer(<<0xE0, 0x01, 0x02>>)
    end
  end

  describe "decode_word_from_buffer/1" do
    test "decodes complete word" do
      buffer = <<5, "hello", "extra">>
      assert {:ok, "hello", "extra"} = Streaming.decode_word_from_buffer(buffer)
    end

    test "decodes empty word (end of sentence marker)" do
      buffer = <<0, "rest">>
      assert {:ok, "", "rest"} = Streaming.decode_word_from_buffer(buffer)
    end

    test "returns incomplete for empty buffer" do
      assert :incomplete = Streaming.decode_word_from_buffer(<<>>)
    end

    test "returns incomplete when word is truncated" do
      # Length says 10 bytes, but only 5 available
      buffer = <<10, "hello">>
      assert :incomplete = Streaming.decode_word_from_buffer(buffer)
    end

    test "returns incomplete when length is incomplete" do
      buffer = <<0x80>>
      assert :incomplete = Streaming.decode_word_from_buffer(buffer)
    end
  end

  describe "parse_partial/1" do
    test "parses complete sentence" do
      # Build a complete sentence: "!done" + empty word
      buffer = <<5, "!done", 0>>
      {sentences, rest} = Streaming.parse_partial(buffer)

      assert length(sentences) == 1
      assert rest == <<>>

      [sentence] = sentences
      assert {:done, "!done"} in sentence
    end

    test "parses sentence with data" do
      # "!re" + "=name=ether1" + empty word
      buffer = <<3, "!re", 12, "=name=ether1", 0>>
      {sentences, rest} = Streaming.parse_partial(buffer)

      assert length(sentences) == 1
      assert rest == <<>>

      [sentence] = sentences
      assert {:re, "!re"} in sentence
      assert {false, "=name=ether1"} in sentence
    end

    test "parses multiple complete sentences" do
      # First sentence: "!re" + "=x=1" + empty
      # Second sentence: "!done" + empty
      buffer = <<3, "!re", 4, "=x=1", 0, 5, "!done", 0>>
      {sentences, rest} = Streaming.parse_partial(buffer)

      assert length(sentences) == 2
      assert rest == <<>>
    end

    test "returns incomplete sentence data in rest" do
      # Complete sentence + incomplete sentence
      buffer = <<5, "!done", 0, 3, "!r">>
      {sentences, rest} = Streaming.parse_partial(buffer)

      assert length(sentences) == 1
      assert rest == <<3, "!r">>
    end

    test "handles empty buffer" do
      {sentences, rest} = Streaming.parse_partial(<<>>)
      assert sentences == []
      assert rest == <<>>
    end

    test "handles incomplete first sentence" do
      buffer = <<5, "!do">>
      {sentences, rest} = Streaming.parse_partial(buffer)

      assert sentences == []
      assert rest == <<5, "!do">>
    end
  end

  describe "sentence_status/1" do
    test "returns :done for done sentence" do
      sentence = [{:done, "!done"}, {false, "=ret=value"}]
      assert Streaming.sentence_status(sentence) == :done
    end

    test "returns :trap for trap sentence" do
      sentence = [{:trap, "!trap"}, {false, "=message=error"}]
      assert Streaming.sentence_status(sentence) == :trap
    end

    test "returns :fatal for fatal sentence" do
      sentence = [{:fatal, "!fatal"}]
      assert Streaming.sentence_status(sentence) == :fatal
    end

    test "returns :re for data sentence" do
      sentence = [{:re, "!re"}, {false, "=name=ether1"}]
      assert Streaming.sentence_status(sentence) == :re
    end

    test "returns nil for sentence without status" do
      sentence = [{false, "=name=value"}]
      assert Streaming.sentence_status(sentence) == nil
    end
  end

  describe "extract_tag/1" do
    test "extracts tag from sentence" do
      sentence = [{false, "=.tag=s123"}, {:re, "!re"}, {false, "=name=ether1"}]
      assert Streaming.extract_tag(sentence) == "s123"
    end

    test "returns nil when no tag present" do
      sentence = [{:done, "!done"}]
      assert Streaming.extract_tag(sentence) == nil
    end
  end
end
