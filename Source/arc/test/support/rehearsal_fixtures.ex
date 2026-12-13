# Copyright (c) Cratis. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

defmodule ArcRehearsals.App do
  @moduledoc false
  # The availability fixtures, with two rehearsals: Staging grants Plus and suspends the Plain feature.
  use Cratis.Arc.Application,
    otp_app: :cratis_arc,
    artifacts: [
      ArcAvail.Fleet.Open.Ping,
      ArcAvail.Fleet.Gated.Dock,
      ArcAvail.Fleet.Plain.Admin,
      ArcAvail.Fleet.Plain.Vessels
    ],
    identity_details: ArcFixtures.Identity.Provider,
    availability: [
      definition: ArcAvail.Fleet.Vessels.Availability,
      audience_source: Cratis.Arc.Availability.Memory,
      suspension_source: Cratis.Arc.Availability.Memory
    ],
    policies: [testers: ArcRehearsals.TestersPolicy],
    rehearsals: [
      # Available to Admin holders, for testers; testers holding Admin may narrow inside it.
      [
        name: "Staging",
        description: "Against partners' test systems",
        available: [for: "Admin"],
        authorize: :testers,
        overrides: [permission: :narrow, authorize: "testers"],
        grants: ["Plus"],
        suspends: ["Fleet/Plain"],
        chronicle: [allow_merge: true]
      ],
      # For testers; Preview holders may widen inside it.
      [
        name: "Demo",
        authorize: :testers,
        overrides: [permission: :widen, available: [for: "Preview"]]
      ],
      # Declares no gate: nobody may select it outside development.
      [name: "Sealed"]
    ]
end

defmodule ArcRehearsals.TestersPolicy do
  @moduledoc false
  @behaviour Cratis.Arc.Policy

  @impl true
  def authorize?(ctx, %Cratis.Arc.Rehearsals.Rehearsal{}), do: "tester" in ctx.principal.roles
end

defmodule ArcRehearsals.Audit do
  @moduledoc false
  # Sends every audited record to the process that asked for it.
  @behaviour Cratis.Arc.Audit

  @impl true
  def record(record) do
    if pid = :persistent_term.get({__MODULE__, :listener}, nil), do: send(pid, {:audited, record})
    :ok
  end
end

defmodule ArcRehearsals.FailingAudit do
  @moduledoc false
  @behaviour Cratis.Arc.Audit

  @impl true
  def record(_record), do: raise("the audit trail is down")
end

defmodule ArcRehearsals.TesterPolicy do
  @moduledoc false
  # Only Staging, and only for testers; testers may narrow.
  @behaviour Cratis.Arc.Switching.Policy

  @impl true
  def access_to(caller, rehearsal),
    do:
      if(rehearsal.name == "Staging" and "tester" in caller.principal.roles,
        do: :selectable,
        else: :forbidden
      )

  @impl true
  def override_permission(caller, _rehearsal),
    do: if("tester" in caller.principal.roles, do: :narrow, else: :none)
end

defmodule ArcRehearsals.ChronicleApp do
  @moduledoc false
  # Appends through the client ArcRehearsals.Chronicle; Staging may be merged into production, Demo not.
  use Cratis.Arc.Application,
    otp_app: :cratis_arc,
    artifacts: [ArcFixtures.Authors.Registration.RegisterAuthor],
    chronicle: [client: ArcRehearsals.Chronicle],
    rehearsals: [
      [name: "Staging", chronicle: [allow_merge: true]],
      [name: "Demo"]
    ]
end
