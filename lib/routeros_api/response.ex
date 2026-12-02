defmodule RouterosApi.Response do
  @moduledoc """
  Response parsing for MikroTik RouterOS API.

  Converts raw sentence data into Elixir-friendly structures.

  ## Response Format

  RouterOS responses consist of sentences with status words:
  - `!done` - Successful completion
  - `!trap` - Error from RouterOS
  - `!fatal` - Fatal error (the router closes the connection)
  - `!empty` - No results (RouterOS 7.18+)

  Data attributes are in the format `=key=value`.

  ## Examples

      # Input: [["!done", "=name=ether1", "=type=ether"]]
      # Output: {:ok, [%{"name" => "ether1", "type" => "ether"}]}

      # Input: [["!trap", "=message=no such item"]]
      # Output: {:error, %RouterosApi.Error{type: :trap, message: "no such item"}}
  """

  alias RouterosApi.Error

  @doc """
  Parses a block of sentences into structured data.

  Returns `{:ok, data}` on success or `{:error, error}` on failure.

  ## Examples

      iex> RouterosApi.Response.parse([["!done", "=name=ether1", "=type=ether"]])
      {:ok, [%{"name" => "ether1", "type" => "ether"}]}

      iex> RouterosApi.Response.parse([["!done"]])
      {:ok, []}
  """
  @spec parse([[String.t()]]) :: {:ok, [map()]} | {:error, Error.t()}
  def parse(sentences) when is_list(sentences) do
    cond do
      fatal = Enum.find(sentences, &("!fatal" in &1)) ->
        {:error, sentence_error(fatal, :fatal)}

      trap = Enum.find(sentences, &("!trap" in &1)) ->
        {:error, sentence_error(trap, :trap)}

      true ->
        data =
          sentences
          |> Enum.filter(&data_sentence?/1)
          |> Enum.map(&parse_sentence/1)

        {:ok, data}
    end
  end

  @doc """
  Parses a single sentence into a map.

  Filters out status words and converts attributes to key-value pairs.

  ## Examples

      iex> RouterosApi.Response.parse_sentence(["=name=ether1", "=type=ether"])
      %{"name" => "ether1", "type" => "ether"}

      iex> RouterosApi.Response.parse_sentence(["!done", "=name=value"])
      %{"name" => "value"}
  """
  @spec parse_sentence([String.t()]) :: map()
  def parse_sentence(words) when is_list(words) do
    words
    |> Enum.reject(&status_word?/1)
    |> Enum.map(&parse_attribute/1)
    |> Enum.reject(&is_nil/1)
    |> Map.new()
  end

  @doc """
  Parses an attribute string into a {key, value} tuple.

  ## Examples

      iex> RouterosApi.Response.parse_attribute("=name=ether1")
      {"name", "ether1"}

      iex> RouterosApi.Response.parse_attribute("=disabled=false")
      {"disabled", false}

      iex> RouterosApi.Response.parse_attribute("=running=true")
      {"running", true}
  """
  @spec parse_attribute(String.t()) :: {String.t(), term()} | nil
  def parse_attribute("=" <> rest) do
    case String.split(rest, "=", parts: 2) do
      [key, value] ->
        {key, coerce_value(value)}

      [key] ->
        {key, ""}

      _ ->
        nil
    end
  end

  def parse_attribute(_), do: nil

  @doc """
  Coerces string values to appropriate Elixir types.

  ## Examples

      iex> RouterosApi.Response.coerce_value("true")
      true

      iex> RouterosApi.Response.coerce_value("false")
      false

      iex> RouterosApi.Response.coerce_value("yes")
      true

      iex> RouterosApi.Response.coerce_value("no")
      false

      iex> RouterosApi.Response.coerce_value("hello")
      "hello"
  """
  @spec coerce_value(String.t()) :: term()
  def coerce_value("true"), do: true
  def coerce_value("false"), do: false
  def coerce_value("yes"), do: true
  def coerce_value("no"), do: false
  def coerce_value(value), do: value

  @doc """
  Checks if a word is a status word.

  ## Examples

      iex> RouterosApi.Response.status_word?("!done")
      true

      iex> RouterosApi.Response.status_word?("=name=value")
      false
  """
  @spec status_word?(String.t()) :: boolean()
  def status_word?("!" <> _), do: true
  def status_word?(_), do: false

  @doc """
  Identifies the type of a sentence based on its status word.

  Returns:
  - `:data` for `!re` (reply/data continues)
  - `:done` for `!done` (success)
  - `:trap` for `!trap` (error)
  - `:fatal` for `!fatal` (fatal error)
  - `:unknown` if no status word found

  ## Examples

      iex> RouterosApi.Response.sentence_type(["!re", "=name=ether1"])
      :data

      iex> RouterosApi.Response.sentence_type(["!done"])
      :done

      iex> RouterosApi.Response.sentence_type(["!trap", "=message=error"])
      :trap

      iex> RouterosApi.Response.sentence_type(["=name=value"])
      :unknown
  """
  @spec sentence_type([String.t()]) :: :data | :done | :trap | :fatal | :unknown
  def sentence_type(sentence) when is_list(sentence) do
    cond do
      Enum.member?(sentence, "!re") -> :data
      Enum.member?(sentence, "!done") -> :done
      Enum.member?(sentence, "!trap") -> :trap
      Enum.member?(sentence, "!fatal") -> :fatal
      true -> :unknown
    end
  end

  ## Private Functions

  # Sentences with attributes are data. Bare status sentences such as
  # `["!done"]` or `["!empty"]` (RouterOS 7.18+) carry no data.
  defp data_sentence?(sentence) do
    Enum.any?(sentence, &String.starts_with?(&1, "=")) or
      not Enum.any?(sentence, &status_word?/1)
  end

  # `!trap` carries `=message=` (and optionally `=category=`); `!fatal`
  # carries the reason as a bare word, e.g. `["!fatal", "not logged in"]`.
  defp sentence_error(sentence, type) do
    message =
      raw_attribute(sentence, "message") ||
        Enum.find(sentence, "Unknown error", &(not String.starts_with?(&1, ["!", "=", "."])))

    details =
      case raw_attribute(sentence, "category") do
        nil -> %{}
        category -> %{category: category}
      end

    Error.new(type, message, details)
  end

  defp raw_attribute(sentence, key) do
    prefix = "=" <> key <> "="

    Enum.find_value(sentence, fn word ->
      if String.starts_with?(word, prefix),
        do: binary_part(word, byte_size(prefix), byte_size(word) - byte_size(prefix))
    end)
  end
end
