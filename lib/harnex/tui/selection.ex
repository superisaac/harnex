defmodule Harnex.TUI.Selection do
  @moduledoc """
  Pure mouse text selection over rendered transcript rows.

  A position is a `{row, column}` tuple. Rows are zero-based indexes into the
  transcript rows that the TUI renders, and columns are zero-based grapheme
  offsets inside a row. The resulting range is half-open, so the text that is
  copied is exactly the graphemes covered by the drag.
  """

  @type position :: {non_neg_integer(), non_neg_integer()}
  @type t :: %__MODULE__{anchor: position() | nil, head: position() | nil}
  @type rows :: [[String.t()]]

  defstruct anchor: nil, head: nil

  @doc "Creates an empty selection."
  @spec new() :: t()
  def new, do: %__MODULE__{}

  @doc "Returns true when the selection has both an anchor and a head."
  @spec active?(t()) :: boolean()
  def active?(%__MODULE__{anchor: nil}), do: false
  def active?(%__MODULE__{head: nil}), do: false
  def active?(%__MODULE__{}), do: true

  @doc "Starts a selection at one position."
  @spec start(t(), position()) :: t()
  def start(%__MODULE__{}, {row, column} = position)
      when is_integer(row) and row >= 0 and is_integer(column) and column >= 0,
      do: %__MODULE__{anchor: position, head: position}

  @doc "Moves the selection head while keeping the anchor."
  @spec extend(t(), position()) :: t()
  def extend(%__MODULE__{anchor: nil} = selection, position), do: start(selection, position)

  def extend(%__MODULE__{} = selection, {row, column} = position)
      when is_integer(row) and row >= 0 and is_integer(column) and column >= 0,
      do: %{selection | head: position}

  @doc "Clears the selection."
  @spec clear(t()) :: t()
  def clear(%__MODULE__{}), do: new()

  @doc "Returns the normalized half-open range, or `nil` when inactive."
  @spec range(t()) :: {position(), position()} | nil
  def range(%__MODULE__{anchor: {_, _} = anchor, head: {_, _} = head}) do
    if before?(head, anchor), do: {head, anchor}, else: {anchor, head}
  end

  def range(%__MODULE__{}), do: nil

  @doc """
  Returns the selected `{start, finish}` grapheme span for one row.

  `row_length` bounds the span so a drag past the end of a short row does not
  select trailing blanks. Rows outside the range return `nil`.
  """
  @spec row_span(t() | nil, non_neg_integer(), non_neg_integer()) ::
          {non_neg_integer(), non_neg_integer()} | nil
  def row_span(nil, _row_index, _row_length), do: nil

  def row_span(%__MODULE__{} = selection, row_index, row_length)
      when is_integer(row_index) and row_index >= 0 and is_integer(row_length) and row_length >= 0 do
    case range(selection) do
      {{start_row, start_column}, {finish_row, finish_column}} ->
        cond do
          row_index < start_row or row_index > finish_row ->
            nil

          true ->
            start = if row_index == start_row, do: min(start_column, row_length), else: 0

            finish =
              if row_index == finish_row, do: min(finish_column, row_length), else: row_length

            if finish > start, do: {start, finish}, else: nil
        end

      nil ->
        nil
    end
  end

  @doc """
  Extracts the selected text from rendered rows.

  Rows are lists of graphemes, and selected rows are joined with newlines.
  """
  @spec extract(rows(), t()) :: String.t()
  def extract(rows, %__MODULE__{} = selection) when is_list(rows) do
    case range(selection) do
      nil ->
        ""

      {{start_row, _start_column}, {finish_row, _finish_column}} ->
        last_row = max(length(rows) - 1, 0)

        start_row..min(finish_row, last_row)//1
        |> Enum.map(fn row_index ->
          row = Enum.at(rows, row_index, [])

          case row_span(selection, row_index, length(row)) do
            nil -> ""
            {start, finish} -> row |> Enum.slice(start, finish - start) |> Enum.join()
          end
        end)
        |> Enum.join("\n")
    end
  end

  defp before?({row_a, column_a}, {row_b, column_b}),
    do: row_a < row_b or (row_a == row_b and column_a < column_b)
end
