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
    rehearsals: [
      [
        name: "Staging",
        description: "Against partners' test systems",
        grants: ["Plus"],
        suspends: ["Fleet/Plain"]
      ],
      [name: "Demo"]
    ]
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
  def can_select_rehearsal?(_app, principal, rehearsal),
    do: rehearsal.name == "Staging" and "tester" in principal.roles

  @impl true
  def override_permission(_app, principal),
    do: if("tester" in principal.roles, do: :narrow, else: :none)
end
