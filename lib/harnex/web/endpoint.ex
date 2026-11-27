defmodule Harnex.Web.Endpoint do
  use Phoenix.Endpoint, otp_app: :harnex

  plug(Plug.Static,
    at: "/",
    from: {:harnex, "priv/web"},
    only: ~w(app.js app.css markdown.js icons)
  )

  plug(Plug.RequestId)
  plug(Plug.Parsers, parsers: [:json], pass: ["application/json"], json_decoder: Jason)
  plug(Plug.Session, store: :cookie, key: "_ear_web", signing_salt: "ear_web_session")
  plug(Harnex.Web.Router)
end

defmodule Harnex.Web.ErrorHTML do
  def render(template, _assigns), do: Phoenix.Controller.status_message_from_template(template)
end

defmodule Harnex.Web.ErrorJSON do
  def render(template, _assigns),
    do: %{error: Phoenix.Controller.status_message_from_template(template)}
end
