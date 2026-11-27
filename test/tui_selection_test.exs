defmodule Harnex.TUISelectionTest do
  use ExUnit.Case, async: true

  alias Harnex.TUI.Selection

  defp selection(from, to) do
    Selection.new() |> Selection.start(from) |> Selection.extend(to)
  end

  test "range normalizes forward and backward drags" do
    assert Selection.range(selection({1, 2}, {3, 4})) == {{1, 2}, {3, 4}}
    assert Selection.range(selection({3, 4}, {1, 2})) == {{1, 2}, {3, 4}}
    assert Selection.range(Selection.new()) == nil
  end

  test "row_span clamps to a row and skips rows outside the range" do
    selected = selection({0, 2}, {2, 2})

    assert Selection.row_span(selected, 0, 5) == {2, 5}
    assert Selection.row_span(selected, 1, 5) == {0, 5}
    assert Selection.row_span(selected, 2, 5) == {0, 2}
    assert Selection.row_span(selected, 3, 5) == nil
    assert Selection.row_span(nil, 0, 5) == nil
  end

  test "extract joins the selected graphemes of each row" do
    rows = [String.graphemes("alpha"), String.graphemes("beta"), String.graphemes("gamma")]

    assert Selection.extract(rows, selection({0, 2}, {2, 3})) == "pha\nbeta\ngam"
    assert Selection.extract(rows, selection({1, 0}, {1, 2})) == "be"
    assert Selection.extract(rows, selection({2, 5}, {0, 0})) == "alpha\nbeta\ngamma"
    assert Selection.extract(rows, Selection.new()) == ""
  end

  test "extract handles wide graphemes without splitting them" do
    rows = [String.graphemes("a界🙂z")]

    assert Selection.extract(rows, selection({0, 1}, {0, 3})) == "界🙂"
  end

  test "extract ignores rows past the rendered transcript" do
    rows = [String.graphemes("only")]

    assert Selection.extract(rows, selection({0, 0}, {5, 0})) == "only"
  end
end
