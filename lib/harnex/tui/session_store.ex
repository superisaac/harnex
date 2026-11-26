defmodule Harnex.TUI.SessionStore do
  @moduledoc """
  Versioned append-only persistence for TUI events.

  Records are length-prefixed Erlang terms so a truncated final record can be
  detected without discarding the readable prefix.
  """

  alias Harnex.TUI.{Adapter, Event, State}

  @version 1

  @remembered_options [
    :provider,
    :endpoint,
    :model_timeout,
    :stream,
    :ansi,
    :fullscreen,
    :skill_roots,
    :max_turns,
    :max_tool_calls,
    :max_output_chars,
    :max_elapsed_ms,
    :tool_timeout_ms,
    :verbose,
    :transcript_limit
  ]

  @doc "Returns the user-level directory holding persisted TUI sessions."
  @spec directory() :: Path.t()
  def directory do
    Application.get_env(:harnex, :session_directory) ||
      Path.join([System.user_home!(), ".harnex", "agent", "sessions"])
  end

  @spec path(String.t()) :: Path.t()
  def path(run_id) when is_binary(run_id) do
    safe_id = String.replace(run_id, ~r/[^a-zA-Z0-9_.-]/, "_")
    Path.join(directory(), safe_id <> ".log")
  end

  @spec path(Path.t(), String.t()) :: Path.t()
  def path(_workspace, run_id), do: path(run_id)

  @doc """
  Captures resumable session configuration.

  Credentials, adapters, subscribers, callbacks, and other runtime handles are
  deliberately excluded.
  """
  @spec capture_session(State.t(), keyword()) :: map()
  def capture_session(%State{} = state, run_opts) do
    settings =
      Enum.reduce(@remembered_options, %{}, fn key, acc ->
        case Keyword.fetch(run_opts, key) do
          {:ok, value} -> Map.put(acc, key, value)
          :error -> acc
        end
      end)

    %{
      workspace: Path.expand(state.workspace),
      model: Keyword.get(run_opts, :model, state.model),
      permission: state.permission,
      settings: settings
    }
  end

  @doc "Converts persisted session metadata back into TUI options."
  @spec session_options(map()) :: keyword()
  def session_options(metadata) when is_map(metadata) do
    settings = Map.get(metadata, :settings) || %{}

    settings
    |> Map.merge(%{
      workspace: Map.get(metadata, :workspace),
      model: Map.get(metadata, :model),
      permission: Map.get(metadata, :permission)
    })
    |> Enum.reject(fn {_key, value} -> is_nil(value) end)
    |> Enum.map(fn {key, value} -> {key, value} end)
  end

  @doc "Returns the resumable metadata stored in a session log."
  @spec session_info(Path.t()) :: {:ok, map()} | :none | {:error, term()}
  def session_info(path) do
    with {:ok, events, _metadata} <- load(path) do
      case Enum.find(events, &session_info_event?/1) do
        %Event{data: data} -> {:ok, data}
        nil -> :none
      end
    end
  end

  @doc "Writes session metadata once, before the first event of a new session."
  @spec ensure_session(Path.t(), String.t(), map()) :: :ok | {:error, term()}
  def ensure_session(path, session_id, metadata) do
    case session_info(path) do
      {:ok, _existing} ->
        :ok

      :none ->
        data = Map.put(metadata, :session_id, session_id)
        append(path, Event.new(:session_started, session_id, data))

      error ->
        error
    end
  end

  @doc "Captures and persists a new session's metadata."
  @spec start_session(Path.t(), String.t(), State.t(), keyword()) :: :ok | {:error, term()}
  def start_session(path, session_id, %State{} = state, run_opts) do
    ensure_session(path, session_id, capture_session(state, run_opts))
  end

  @spec append(Path.t(), Event.t()) :: :ok | {:error, term()}
  def append(path, %Event{} = event) do
    record = :erlang.term_to_binary({@version, event})
    payload = <<byte_size(record)::32, record::binary>>
    File.mkdir_p(Path.dirname(path))
    File.write(path, payload, [:append, :binary])
  end

  @spec load(Path.t()) :: {:ok, [Event.t()], keyword()} | {:error, term()}
  def load(path) do
    case File.read(path) do
      {:ok, binary} -> decode(binary, [], [])
      {:error, :enoent} -> {:ok, [], recovered: false}
      error -> error
    end
  end

  @doc "Loads a session and replays its stable events into a TUI state."
  @spec resume(Path.t(), State.t()) :: {:ok, State.t(), keyword()} | {:error, term()}
  def resume(path, state \\ State.new()) do
    with {:ok, events, metadata} <- load(path) do
      restored = Enum.reduce(events, state, &Adapter.apply(&2, &1))
      {:ok, restored, metadata}
    end
  end

  @doc "Returns the last committed event in a session log, if present."
  @spec last(Path.t()) :: {:ok, Event.t() | nil} | {:error, term()}
  def last(path) do
    with {:ok, events, _metadata} <- load(path), do: {:ok, List.last(events)}
  end

  @spec exists?(Path.t()) :: boolean()
  def exists?(path), do: File.exists?(path)

  @doc "Builds conversation messages from a restored TUI projection."
  def messages(%State{blocks: blocks}) do
    Enum.reduce(blocks, [], fn
      %{kind: :user_message, content: content}, acc ->
        acc ++ [Harnex.Conversation.Message.new(:user, IO.iodata_to_binary(content))]

      %{kind: :assistant_message_completed, content: content}, acc ->
        acc ++ [Harnex.Conversation.Message.new(:assistant, IO.iodata_to_binary(content))]

      %{kind: :assistant_message, content: content}, acc ->
        acc ++ [Harnex.Conversation.Message.new(:assistant, IO.iodata_to_binary(content))]

      _, acc ->
        acc
    end)
  end

  @doc "Reconstructs TUI state from the production RunStore snapshot."
  @spec resume_run(String.t(), State.t()) :: {:ok, State.t()} | {:error, term()}
  def resume_run(run_id, state \\ State.new()) do
    case Harnex.RunStore.get(run_id) do
      {:ok, snapshot} -> {:ok, replay_snapshot(state, snapshot)}
      error -> error
    end
  end

  defp replay_snapshot(state, snapshot) do
    state = %{state | session_id: snapshot[:run_id], status: snapshot[:status] || :idle}

    transcript = Map.get(snapshot, :transcript)

    messages =
      if is_struct(transcript),
        do: transcript.messages,
        else: Map.get(transcript || %{}, :messages, [])

    Enum.reduce(messages, state, fn message, acc ->
      kind = if message.role == :user, do: :user_message, else: :assistant_message_completed
      State.append(acc, kind, message.content)
    end)
  end

  defp decode(<<>>, events, warnings),
    do: {:ok, Enum.reverse(events), warnings: warnings, recovered: warnings == []}

  defp decode(<<size::32, rest::binary>>, events, warnings) when byte_size(rest) >= size do
    record = binary_part(rest, 0, size)
    tail = binary_part(rest, size, byte_size(rest) - size)

    case decode_record(record) do
      {:ok, event} ->
        decode(tail, [event | events], warnings)

      {:error, reason} ->
        {:ok, Enum.reverse(events),
         warnings: [{:invalid_record, reason} | warnings], recovered: false}
    end
  end

  defp decode(_truncated, events, warnings),
    do:
      {:ok, Enum.reverse(events),
       warnings: [{:truncated_record, :incomplete} | warnings], recovered: false}

  defp decode_record(record) do
    try do
      decode_term(:erlang.binary_to_term(record, [:safe]))
    rescue
      ArgumentError ->
        try do
          decode_term(:erlang.binary_to_term(record))
        rescue
          _ -> {:error, :invalid_term}
        end

      _ ->
        {:error, :invalid_term}
    end
  end

  defp decode_term({@version, %Event{} = event}) do
    if Event.valid?(event), do: {:ok, event}, else: {:error, :invalid_event}
  end

  defp decode_term({version, _event}), do: {:error, {:unsupported_version, version}}
  defp decode_term(_), do: {:error, :invalid_shape}

  defp session_info_event?(%Event{kind: :session_started, data: data}) when is_map(data),
    do: Map.has_key?(data, :workspace) and Map.has_key?(data, :settings)

  defp session_info_event?(_), do: false
end
