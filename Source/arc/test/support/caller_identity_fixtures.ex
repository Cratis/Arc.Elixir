# Copyright (c) Cratis. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

defmodule ArcCaller.Orders.Mine do
  @moduledoc "Queries scoped to the caller."
  use Cratis.Arc.ReadModel, model: ArcFixtures.Authors.Author

  # Tells the spec that the query ran, and what it was given. Observable queries run in another
  # process, so the spec registers itself under a name.
  def probe(args) do
    if pid = Process.whereis(:caller_identity_probe), do: send(pid, {:ran, args})
  end

  query :mine, params: [user_id: {:caller_identity, :id}, category: :string], many: true do
    probe(args)
    {:ok, [%ArcFixtures.Authors.Author{id: user_id, name: category}]}
  end

  query :named, params: [user_name: {:caller_identity, :user_name}], many: true do
    probe(args)
    {:ok, [%ArcFixtures.Authors.Author{id: "n", name: user_name}]}
  end

  observe :live_mine,
    params: [user_id: {:caller_identity, :id}, category: {:string, optional: true}],
    many: true,
    topics: ["caller-identity"] do
    probe(args)
    {:ok, [%ArcFixtures.Authors.Author{id: user_id, name: category || "none"}]}
  end
end

defmodule ArcCaller.Orders.TenantClash do
  @moduledoc "A caller-identity parameter that shadows the tenant query parameter."
  use Cratis.Arc.ReadModel, model: ArcFixtures.Authors.Author

  query :clash, params: [tenant_id: {:caller_identity, :id}], many: true do
    {:ok, []}
  end
end

defmodule ArcCaller.App do
  use Cratis.Arc.Application, otp_app: :cratis_arc, artifacts: [ArcCaller.Orders.Mine]
end

defmodule ArcCaller.TenantApp do
  use Cratis.Arc.Application, otp_app: :cratis_arc, artifacts: [ArcCaller.Orders.TenantClash]
end

defmodule ArcCallerAvail.Fleet.Mine do
  @moduledoc "A caller-scoped query behind an availability condition that can fail."
  use Cratis.Arc.ReadModel, model: ArcAvail.Vessel
  allow_anonymous()

  query :mine,
    many: true,
    available: [for: "Admin", when: ArcAvail.HasReported],
    params: [user_id: {:caller_identity, :id}] do
    {:ok, []}
  end
end

defmodule ArcCallerAvail.App do
  use Cratis.Arc.Application,
    otp_app: :cratis_arc,
    artifacts: [ArcCallerAvail.Fleet.Mine],
    availability: [
      definition: ArcAvail.Fleet.Vessels.Availability,
      audience_source: Cratis.Arc.Availability.Memory,
      suspension_source: Cratis.Arc.Availability.Memory
    ]
end
