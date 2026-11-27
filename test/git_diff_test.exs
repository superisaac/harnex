defmodule Harnex.GitDiffTest do
  use ExUnit.Case, async: true

  alias Harnex.Tools.GitDiff

  if System.find_executable("git") == nil do
    @moduletag skip: "git is not installed"
  end

  setup do
    root = Path.join(System.tmp_dir!(), "harnex-git-diff-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf(root) end)

    git!(root, ["init", "-q"])
    git!(root, ["config", "user.email", "harnex@example.com"])
    git!(root, ["config", "user.name", "Harnex Test"])
    git!(root, ["config", "commit.gpgsign", "false"])
    File.write!(Path.join(root, "README.md"), "hello\n")
    git!(root, ["add", "README.md"])
    git!(root, ["commit", "-q", "-m", "initial"])

    {:ok, root: root}
  end

  test "diffs the working tree", %{root: root} do
    File.write!(Path.join(root, "README.md"), "hello\nworld\n")

    assert {:ok, output} = GitDiff.execute(%{}, %{workspace: root})
    assert output =~ "diff --git a/README.md b/README.md"
    assert output =~ "+world"
  end

  test "returns an empty diff when nothing changed", %{root: root} do
    assert {:ok, ""} = GitDiff.execute(%{}, %{workspace: root})
  end

  test "diffs the index with staged", %{root: root} do
    File.write!(Path.join(root, "README.md"), "hello\nstaged\n")

    assert {:ok, ""} = GitDiff.execute(%{"staged" => true}, %{workspace: root})

    git!(root, ["add", "README.md"])

    assert {:ok, output} = GitDiff.execute(%{"staged" => true}, %{workspace: root})
    assert output =~ "+staged"
  end

  test "limits the diff to one path", %{root: root} do
    File.write!(Path.join(root, "README.md"), "hello\nreadme\n")
    File.write!(Path.join(root, "other.txt"), "other\n")
    git!(root, ["add", "other.txt"])

    assert {:ok, output} =
             GitDiff.execute(%{"path" => "other.txt", "staged" => true}, %{
               workspace: root
             })

    assert output =~ "other.txt"
    refute output =~ "README.md"
  end

  test "returns a diffstat with stat", %{root: root} do
    File.write!(Path.join(root, "README.md"), "hello\nworld\n")

    assert {:ok, output} = GitDiff.execute(%{"stat" => true}, %{workspace: root})
    assert output =~ "README.md"
    assert output =~ "1 file changed"
  end

  test "diffs against a revision", %{root: root} do
    File.write!(Path.join(root, "README.md"), "hello\ncommitted\n")
    git!(root, ["commit", "-q", "-am", "second"])
    File.write!(Path.join(root, "README.md"), "hello\ncommitted\nworking\n")

    assert {:ok, output} = GitDiff.execute(%{"rev" => "HEAD~1"}, %{workspace: root})
    assert output =~ "+committed"
  end

  test "rejects revisions that look like git options" do
    assert {:error, :invalid_revision} = GitDiff.validate(%{"rev" => "--output=/tmp/pwned"})
    assert {:error, :invalid_revision} = GitDiff.validate(%{"rev" => "HEAD; rm -rf /"})
    assert :ok = GitDiff.validate(%{"rev" => "origin/main..HEAD"})
    assert GitDiff.valid_revision?("HEAD~1")
    refute GitDiff.valid_revision?("-p")
    refute GitDiff.valid_revision?(nil)
  end

  test "rejects paths outside the workspace", %{root: root} do
    assert {:error, :path_outside_workspace} =
             GitDiff.execute(%{"path" => "../outside"}, %{workspace: root})
  end

  test "reports a workspace that is not a git repository" do
    root = Path.join(System.tmp_dir!(), "harnex-not-git-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf(root) end)

    assert {:error, :not_a_git_repository} = GitDiff.execute(%{}, %{workspace: root})
  end

  test "truncates large diffs at max_bytes", %{root: root} do
    File.write!(Path.join(root, "README.md"), String.duplicate("changed line\n", 200))

    assert {:ok, output} = GitDiff.execute(%{}, %{workspace: root, max_bytes: 80})
    assert output =~ "git diff truncated at 80 bytes"
    assert byte_size(output) < 300
  end

  test "validates its arguments" do
    assert {:error, :expected_arguments} = GitDiff.validate("nope")
    assert {:error, :expected_path} = GitDiff.validate(%{"path" => "  "})
    assert {:error, :expected_staged_boolean} = GitDiff.validate(%{"staged" => "yes"})
    assert {:error, :expected_stat_boolean} = GitDiff.validate(%{"stat" => "yes"})
    assert :ok = GitDiff.validate(%{})
    assert :ok = GitDiff.validate(%{"path" => "lib", "staged" => true, "rev" => "main"})
  end

  defp git!(root, args) do
    {output, status} =
      System.cmd(System.find_executable("git"), args, cd: root, stderr_to_stdout: true)

    if status != 0, do: flunk("git #{Enum.join(args, " ")} failed: #{output}")
    output
  end
end
