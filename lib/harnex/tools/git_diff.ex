defmodule Harnex.Tools.GitDiff do
  @moduledoc """
  Read-only `git diff` access for the configured workspace.

  The tool never runs a shell, never writes, and rejects revisions that could be
  parsed as command options. It is safe to register alongside the read-only file
  tools and to auto-approve for workspace inspection.
  """

  @behaviour Harnex.Tools.Tool

  @default_max_bytes 256_000
  @revision ~r/^[0-9A-Za-z._\/~^@{}=:+-]+$/

  @impl true
  def name, do: "git_diff"

  @impl true
  def description do
    "Show git diff output for the configured workspace. Leave every option empty " <>
      "to diff the working tree. Use staged for the index, rev for a revision or " <>
      "revision range such as origin/main or HEAD~1..HEAD, stat for a summary, and " <>
      "path to limit the diff to one file or directory. An empty result means the " <>
      "workspace has no matching changes."
  end

  def parameters do
    %{
      "type" => "object",
      "properties" => %{
        "path" => %{
          "type" => "string",
          "description" => "Optional path or directory, relative to the workspace."
        },
        "staged" => %{
          "type" => "boolean",
          "description" => "Diff the index against HEAD instead of the working tree."
        },
        "rev" => %{
          "type" => "string",
          "description" =>
            "Optional revision or revision range, for example origin/main or HEAD~1..HEAD."
        },
        "stat" => %{
          "type" => "boolean",
          "description" => "Return a diffstat summary instead of the full patch."
        }
      }
    }
  end

  @impl true
  def validate(args) when is_map(args) do
    path = args[:path] || args["path"]
    rev = args[:rev] || args["rev"]
    staged = args[:staged] || args["staged"] || false
    stat = args[:stat] || args["stat"] || false

    cond do
      not is_nil(path) and not (is_binary(path) and String.trim(path) != "") ->
        {:error, :expected_path}

      not is_nil(rev) and not valid_revision?(rev) ->
        {:error, :invalid_revision}

      not is_boolean(staged) ->
        {:error, :expected_staged_boolean}

      not is_boolean(stat) ->
        {:error, :expected_stat_boolean}

      true ->
        :ok
    end
  end

  def validate(_), do: {:error, :expected_arguments}

  @impl true
  def execute(args, context) when is_map(args) and is_map(context) do
    max_bytes = context[:max_bytes] || @default_max_bytes

    with true <- is_integer(max_bytes) and max_bytes >= 0,
         {:ok, workspace} <- Harnex.Tools.Path.root(context),
         {:ok, path} <- relative_path(args, workspace),
         {:ok, git} <- git_executable() do
      run(git, workspace, diff_args(args, path), max_bytes)
    else
      false -> {:error, :invalid_max_bytes}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "Returns true when a revision string is safe to pass as a git argument."
  @spec valid_revision?(term()) :: boolean()
  def valid_revision?(rev) when is_binary(rev) do
    rev != "" and not String.starts_with?(rev, "-") and Regex.match?(@revision, rev)
  end

  def valid_revision?(_), do: false

  defp relative_path(args, workspace) do
    case args[:path] || args["path"] do
      nil ->
        {:ok, nil}

      path when is_binary(path) ->
        expanded = Path.expand(path, workspace)

        if Harnex.Tools.Path.inside?(expanded, workspace),
          do: {:ok, Path.relative_to(expanded, workspace)},
          else: {:error, :path_outside_workspace}

      _ ->
        {:error, :expected_path}
    end
  end

  defp git_executable do
    case System.find_executable("git") do
      nil -> {:error, :git_not_found}
      git -> {:ok, git}
    end
  end

  defp diff_args(args, path) do
    ["--no-pager", "diff", "--no-color", "--no-ext-diff", "--relative"] ++
      stat_args(args) ++ revision_args(args) ++ path_args(path)
  end

  defp stat_args(args), do: if(flag(args, :stat), do: ["--stat"], else: [])

  defp revision_args(args) do
    rev = args[:rev] || args["rev"]

    cond do
      rev && flag(args, :staged) -> ["--cached", rev]
      rev -> [rev]
      flag(args, :staged) -> ["--cached"]
      true -> []
    end
  end

  defp path_args(nil), do: []
  defp path_args(path), do: ["--", path]

  defp flag(args, key), do: args[key] == true or args[to_string(key)] == true

  defp run(git, workspace, args, max_bytes) do
    port =
      Port.open({:spawn_executable, git}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        {:args, args},
        {:cd, workspace},
        {:env, git_environment()}
      ])

    collect(port, max_bytes, [], 0)
  rescue
    exception -> {:error, {:exception, exception}}
  end

  defp git_environment do
    [
      {~c"GIT_PAGER", ~c"cat"},
      {~c"GIT_TERMINAL_PROMPT", ~c"0"},
      {~c"GIT_OPTIONAL_LOCKS", ~c"0"}
    ]
  end

  defp collect(port, max_bytes, chunks, size) do
    receive do
      {^port, {:data, data}} ->
        cond do
          size + byte_size(data) > max_bytes ->
            Port.close(port)

            {output, _truncated?} =
              truncate(IO.iodata_to_binary(Enum.reverse([data | chunks])), max_bytes)

            {:ok, output}

          true ->
            collect(port, max_bytes, [data | chunks], size + byte_size(data))
        end

      {^port, {:exit_status, 0}} ->
        {:ok, IO.iodata_to_binary(Enum.reverse(chunks))}

      {^port, {:exit_status, status}} ->
        {:error, classify_failure(status, IO.iodata_to_binary(Enum.reverse(chunks)))}
    end
  end

  defp classify_failure(_status, output) do
    if String.contains?(String.downcase(output), "not a git repository"),
      do: :not_a_git_repository,
      else: {:git_error, output |> String.trim() |> String.slice(0, 2_000)}
  end

  defp truncate(binary, max_bytes) when byte_size(binary) <= max_bytes, do: {binary, false}

  defp truncate(binary, max_bytes) do
    kept =
      binary
      |> binary_part(0, max_bytes)
      |> trim_invalid_tail()

    {kept <> "\n… (git diff truncated at #{max_bytes} bytes)", true}
  end

  defp trim_invalid_tail(binary) do
    if String.valid?(binary) or binary == "",
      do: binary,
      else: binary |> binary_part(0, byte_size(binary) - 1) |> trim_invalid_tail()
  end
end
