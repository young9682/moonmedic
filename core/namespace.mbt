///|
priv enum NamespaceMembership {
  Here
  Elsewhere
  Unspecified
}

///|
fn namespace_membership(obj : Json, ns : String) -> NamespaceMembership {
  match field(field(obj, "metadata"), "namespace") {
    String(value) if !value.trim().is_empty() &&
      value.length() == value.trim().length() =>
      if value == ns {
        Here
      } else {
        Elsewhere
      }
    _ => Unspecified
  }
}

///|
fn namespace_conflict(obj : Json, ns : String) -> Bool {
  field(obj, "metadata") is Object(fields) &&
  fields.contains("namespace") &&
  !(namespace_membership(obj, ns) is Here)
}

///|
priv enum Occupancy {
  Occupied
  Excluded
  Uncertain(String, Json)
}

///|
/// A terminal Pod consumes no slot, even if its namespace was omitted.
/// Otherwise missing membership or phase cannot justify reducing usage.
fn pod_occupancy(pod : Json, ns : String) -> Occupancy {
  let phase = field(field(pod, "status"), "phase")
  match phase {
    String("Succeeded") | String("Failed") => return Excluded
    _ => ()
  }
  match namespace_membership(pod, ns) {
    Elsewhere => Excluded
    Unspecified =>
      Uncertain(
        "metadata.namespace",
        field(field(pod, "metadata"), "namespace"),
      )
    Here =>
      match phase {
        String("Running") | String("Pending") => Occupied
        _ => Uncertain("status.phase", phase)
      }
  }
}
