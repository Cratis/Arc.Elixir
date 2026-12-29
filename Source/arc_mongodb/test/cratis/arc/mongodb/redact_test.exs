defmodule Cratis.Arc.MongoDB.RedactTest do
  use ExUnit.Case, async: true

  alias Cratis.Arc.MongoDB.{Options, Redact, ResolvedConnection}

  @url "mongodb+srv://rw-user:s3cr3t%2Bpass@cluster.example.net"

  test "should mask the password of a connection string" do
    assert Redact.connection_string(@url) == "mongodb+srv://rw-user:*****@cluster.example.net"
  end

  test "should leave a connection string without credentials as it is" do
    assert Redact.connection_string("mongodb://localhost:27017/?replicaSet=rs0") ==
             "mongodb://localhost:27017/?replicaSet=rs0"
  end

  test "should not show the password when the options are inspected" do
    shown = inspect(%Options{server: @url, database: "prism"})
    refute shown =~ "s3cr3t"
    assert shown =~ "rw-user:*****@cluster.example.net"
  end

  test "should not show the password when a resolved connection is inspected" do
    shown =
      inspect(%ResolvedConnection{
        connection_string: @url,
        identity: %{user_name: "u", password: "hunter2"}
      })

    refute shown =~ "s3cr3t"
    refute shown =~ "hunter2"
  end

  test "should not show the password in a message a call exits with" do
    message = {:start, %Options{server: @url}, %ResolvedConnection{connection_string: @url}, :key}
    refute inspect(message) =~ "s3cr3t"
  end
end
