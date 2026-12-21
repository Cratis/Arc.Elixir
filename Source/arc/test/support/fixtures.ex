# Copyright (c) Cratis. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

defmodule ArcFixtures.Authors.AuthorId do
  use Cratis.Chronicle.Concept, type: :uuid, event_source_id: true
end

defmodule ArcFixtures.Authors.AuthorRegistered do
  use Cratis.Chronicle.Events.EventType, id: "author-registered"

  schema do
    field :name, :string
  end
end

defmodule ArcFixtures.Authors.Author do
  defstruct id: "", name: "", registered: 0
end

defmodule ArcFixtures.Authors.AuthorReducer do
  use Cratis.Chronicle.Reducers.Reducer, model: ArcFixtures.Authors.Author

  @impl true
  def reduce(
        %ArcFixtures.Authors.AuthorRegistered{} = event,
        %ArcFixtures.Authors.Author{} = model,
        context
      ) do
    %ArcFixtures.Authors.Author{
      model
      | id: context.event_source_id,
        name: event.name,
        registered: model.registered + 1
    }
  end
end

defmodule ArcFixtures.Authors.Registration.RegisterAuthor do
  @moduledoc "Registers a new author."
  use Cratis.Arc.Command

  schema do
    field(:id, ArcFixtures.Authors.AuthorId,
      key: true,
      required: true,
      doc: "Identifies the author."
    )

    field :name, :string, required: true, max_length: 10
    field :email, :string, email: true
    field :age, :integer, min: 0, max: 150
    field :tags, {:list, :string}
  end

  def validate(%__MODULE__{name: "forbidden"}, _ctx),
    do: {:error, Cratis.Arc.Validation.error("That name is not allowed.", [:name])}

  def validate(_command, _ctx), do: :ok

  def handle(%__MODULE__{} = command, _ctx),
    do: {:append, %ArcFixtures.Authors.AuthorRegistered{name: command.name}}
end

defmodule ArcFixtures.Authors.Registration.RenameAuthor do
  @moduledoc "Renames an author; only admins may."
  use Cratis.Arc.Command
  authorize roles: ["admin"]
  response :string

  schema do
    field :id, :uuid, key: true, required: true
    field :name, :string, required: true
  end

  def provide(%__MODULE__{id: id}, _ctx), do: {:ok, %{old_name: "previous-" <> id}}

  def handle(%__MODULE__{} = command, ctx),
    do:
      {:append, %ArcFixtures.Authors.AuthorRegistered{name: command.name}, ctx.provided.old_name}
end

defmodule ArcFixtures.Authors.Registration.Explode do
  @moduledoc false
  use Cratis.Arc.Command
  allow_anonymous()

  schema do
    field :id, :uuid, key: true
  end

  def handle(_command, _ctx), do: raise("boom")
end

defmodule ArcFixtures.Authors.Listing.Authors do
  @moduledoc "Queries over authors."
  use Cratis.Arc.ReadModel, model: ArcFixtures.Authors.Author

  @doc "All authors."
  query :all_authors, many: true do
    {:ok, ArcFixtures.Store.all()}
  end

  query :by_id, params: [id: :uuid], many: false do
    {:ok, Enum.find(ArcFixtures.Store.all(), &(&1.id == id))}
  end

  query :secret_authors, many: true, authorize: [roles: ["admin"]] do
    {:ok, []}
  end

  observe :live_authors, many: true, topics: ["authors"] do
    {:ok, ArcFixtures.Store.all()}
  end
end

defmodule ArcFixtures.Store do
  @moduledoc false
  def start, do: :persistent_term.put(__MODULE__, [])
  def all, do: :persistent_term.get(__MODULE__, [])
  def put(list), do: :persistent_term.put(__MODULE__, list)
end

defmodule ArcFixtures.Identity.Details do
  use Cratis.Arc.Schema

  schema do
    field :display_name, :string, required: true
    field :department, :string
  end
end

defmodule ArcFixtures.Identity.Provider do
  use Cratis.Arc.Identity.Provider, details: ArcFixtures.Identity.Details

  @impl true
  def details(%Cratis.Arc.Identity.Context{name: "banned"}),
    do: {:unauthorized, %ArcFixtures.Identity.Details{display_name: "banned"}}

  def details(%Cratis.Arc.Identity.Context{} = context) do
    {:ok,
     %ArcFixtures.Identity.Details{
       display_name: "Hello " <> context.name,
       department: List.keyfind(context.claims, "department", 0, {nil, nil}) |> elem(1)
     }}
  end
end

defmodule ArcFixtures.Identity.Users do
  @behaviour Cratis.Arc.Identity.UsersProvider

  @impl true
  def users do
    [
      %Cratis.Arc.Identity.User{
        user_id: "ada@example.com",
        user_details: "Ada",
        roles: ["editor"],
        claims: [{"department", "Engineering"}],
        details: %{department: "Engineering"}
      }
    ]
  end
end

defmodule ArcFixtures.Identity.Tenants do
  @behaviour Cratis.Arc.Identity.TenantsProvider

  @impl true
  def tenants, do: [%Cratis.Arc.Identity.Tenant{id: "acme", name: "ACME"}]
end

defmodule ArcFixtures.Journal.EntryWritten do
  use Cratis.Chronicle.Events.EventType, id: "entry-written"

  schema do
    field :text, :string
  end
end

defmodule ArcFixtures.Journal.EntryStruck do
  use Cratis.Chronicle.Events.EventType, id: "entry-struck"

  schema do
  end
end

defmodule ArcFixtures.Journal.Entry do
  # A read model that projects its own events (`define/1`), not a reducer or a projection module.
  use Cratis.Chronicle.ReadModels.ReadModel

  schema do
    field :text, :string
  end

  @impl true
  def define(projection) do
    projection
    |> from(ArcFixtures.Journal.EntryWritten)
    |> removed_with(ArcFixtures.Journal.EntryStruck)
  end
end

defmodule ArcFixtures.Journal.Reading.Entries do
  @moduledoc "Queries over the journal."
  use Cratis.Arc.ReadModel, model: ArcFixtures.Journal.Entry

  query :all_entries do
    {:ok, []}
  end
end

defmodule ArcFixtures.App do
  use Cratis.Arc.Application,
    otp_app: :cratis_arc,
    artifacts: [
      ArcFixtures.Authors.Registration.RegisterAuthor,
      ArcFixtures.Authors.Registration.RenameAuthor,
      ArcFixtures.Authors.Registration.Explode,
      ArcFixtures.Authors.Listing.Authors,
      ArcFixtures.Journal.Reading.Entries,
      ArcFixtures.Identity.Details,
      ArcFixtures.Identity.Provider,
      ArcFixtures.Identity.Users,
      ArcFixtures.Identity.Tenants
    ]
end

defmodule ArcShapes.Circle do
  @moduledoc false
  defstruct radius: 0
end

defmodule ArcShapes.Square do
  @moduledoc false
  defstruct side: 0
end

defmodule ArcShapes.Drawing do
  @moduledoc false
  defstruct id: "", grid: [[0]], status: :draft, shape: nil

  def __arc_types__ do
    [
      grid: {:list, {:list, :integer}},
      status: {:enum, [:draft, :published]},
      shape: {:one_of, [ArcShapes.Circle, ArcShapes.Square]}
    ]
  end
end

defmodule ArcShapes.Shapes.Drawings do
  @moduledoc "Queries over drawings."
  use Cratis.Arc.ReadModel, model: ArcShapes.Drawing
  allow_anonymous()

  query :all_drawings, many: true do
    {:ok, []}
  end
end

defmodule ArcShapes.App do
  use Cratis.Arc.Application,
    otp_app: :cratis_arc,
    artifacts: [ArcShapes.Shapes.Drawings]
end

defmodule ArcFixtures.Roles.GrantsEditor do
  @moduledoc false
  @behaviour Cratis.Arc.RolesProvider

  @impl true
  def roles(_principal, _conn), do: {:ok, ["editor"]}
end

defmodule ArcFixtures.Roles.Unavailable do
  @moduledoc false
  @behaviour Cratis.Arc.RolesProvider

  @impl true
  def roles(_principal, _conn), do: {:error, :unavailable}
end

defmodule ScheduleSupport.SabbaticalEnded do
  use Cratis.Chronicle.Events.EventType, id: "schedule-support-sabbatical-ended"

  schema do
    field :ends_at, :string
  end
end

defmodule ScheduleSupport.EndsSabbatical do
  @moduledoc "A command that schedules the end of what it records; read by the event model spec."
  use Cratis.Arc.Command
  allow_anonymous()

  schema do
    field :id, :uuid, key: true, required: true
  end

  def handle(%__MODULE__{}, _ctx) do
    {:append,
     [
       %ArcFixtures.Authors.AuthorRegistered{name: "n"},
       Cratis.Arc.Schedule.append(
         "k",
         ~U[2027-01-01 00:00:00Z],
         %ScheduleSupport.SabbaticalEnded{ends_at: "2027-01-01T00:00:00Z"}
       )
     ]}
  end
end
