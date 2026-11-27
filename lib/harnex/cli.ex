defmodule Harnex.CLI do
  @moduledoc """
  Command-line entry point for the standalone `harnex` executable.

  The arguments intentionally match `mix harnex.tui`, so a project can use
  either command without changing its workflow.
  """

  @spec main([String.t()]) :: no_return()
  def main(args) do
    case run(args) do
      :ok ->
        :ok

      {:error, message} ->
        IO.puts(:stderr, "harnex: #{message}")
        System.halt(1)
    end
  end

  @spec run([String.t()], keyword()) :: :ok | {:error, String.t()}
  def run(args, opts \\ []) do
    info = Keyword.get(opts, :info, &IO.puts/1)
    start_app = Keyword.get(opts, :start_app, fn -> Application.ensure_all_started(:harnex) end)

    {command, command_args} = command(args)

    if command == :inspect do
      run_inspect(command_args, info, start_app)
    else
      run_tui(command_args, info, start_app)
    end
  end

  defp run_tui(args, info, start_app) do
    if "--help" in args or "-h" in args do
      info.(usage())
      :ok
    else
      with {parsed, [], []} <- parse(args),
           :ok <- start_application(start_app),
           parsed <- normalize(parsed),
           result <- Harnex.TUI.start(parsed) do
        case result do
          {:error, {:workspace_mismatch, recorded, requested}} ->
            {:error,
             "session workspace mismatch: session uses #{recorded}, requested #{requested}"}

          {:error, reason} ->
            {:error, "unable to start TUI: #{inspect(reason)}"}

          _ ->
            :ok
        end
      else
        {:error, message} ->
          {:error, message}

        {_parsed, positional, invalid} ->
          {:error, "invalid options: #{inspect(positional ++ invalid)}"}
      end
    end
  end

  defp run_inspect([run_id], info, start_app) do
    with :ok <- start_application(start_app),
         {:ok, report} <- Harnex.RunInspector.report(run_id) do
      info.(report)
      :ok
    else
      {:error, :not_found} -> {:error, "Run not found: #{run_id}"}
      {:error, reason} -> {:error, "unable to inspect run: #{inspect(reason)}"}
    end
  end

  defp run_inspect(_args, _info, _start_app),
    do: {:error, "usage: harnex inspect RUN_ID"}

  defp command(["tui" | args]), do: {:tui, args}
  defp command(["inspect" | args]), do: {:inspect, args}
  defp command(args), do: {:tui, args}

  def usage do
    """
    Start the Harnex full-screen terminal UI.

    harnex [--workspace DIR] [--endpoint URL] [--model NAME]
    harnex tui [--workspace DIR] [--endpoint URL] [--model NAME]
               [--skill-root PATH] [--no-ansi] [--no-mouse] [--verbose]
               [--resume SESSION_ID]

    harnex inspect RUN_ID

    The workspace defaults to the current directory.
    """
  end

  defp parse(args) do
    OptionParser.parse(args,
      strict: [
        workspace: :string,
        endpoint: :string,
        model: :string,
        skill_root: :keep,
        no_ansi: :boolean,
        no_mouse: :boolean,
        verbose: :boolean,
        resume: :string
      ]
    )
  end

  defp normalize(opts) do
    roots = Keyword.get_values(opts, :skill_root)

    opts
    |> Keyword.delete(:skill_root)
    |> maybe_put_roots(roots)
    |> Keyword.put(:fullscreen, true)
    |> maybe_no_ansi()
    |> maybe_no_mouse()
  end

  defp maybe_put_roots(opts, []), do: opts
  defp maybe_put_roots(opts, roots), do: Keyword.put(opts, :skill_roots, roots)

  defp maybe_no_ansi(opts),
    do: if(Keyword.get(opts, :no_ansi), do: Keyword.put(opts, :ansi, false), else: opts)

  # Without mouse reporting the terminal keeps its native drag selection, which
  # is the alternative to the in-app selection and OSC 52 copy.
  defp maybe_no_mouse(opts) do
    if Keyword.get(opts, :no_mouse, false) do
      opts |> Keyword.delete(:no_mouse) |> Keyword.put(:mouse_tracking, :none)
    else
      Keyword.delete(opts, :no_mouse)
    end
  end

  defp start_application(start_app) do
    case start_app.() do
      {:ok, _apps} -> :ok
      {:error, {:already_started, _app}} -> :ok
      :ok -> :ok
      {:error, reason} -> {:error, "unable to start application: #{inspect(reason)}"}
    end
  end
end
