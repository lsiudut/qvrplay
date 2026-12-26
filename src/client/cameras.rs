//! MCP camera selectors are local to one viewer login or headless endpoint.
//! Only recorder IDs leave this layer for playback, bookmarks and HTTP requests.
use serde_json::{Value, json};
use std::collections::{HashMap, HashSet};

#[derive(Default)]
pub struct Cameras {
    rows: Vec<Value>,
    next: usize,
}

impl From<Vec<Value>> for Cameras {
    fn from(rows: Vec<Value>) -> Self {
        let mut cameras = Self::default();
        cameras.refresh(rows);
        cameras
    }
}

impl Cameras {
    pub fn rows(&self) -> &[Value] {
        &self.rows
    }

    pub fn refresh(&mut self, mut rows: Vec<Value>) {
        // Keep aliases stable across discovery reordering. Never recycle a removed
        // camera's alias for another camera during the lifetime of this endpoint.
        let previous: HashMap<_, _> = self
            .rows
            .iter()
            .map(|c| (c["id"].as_str().unwrap(), &c["alias"]))
            .collect();
        let reserved: HashSet<_> = rows
            .iter()
            .flat_map(|c| [c["id"].as_str(), c["name"].as_str()])
            .flatten()
            .map(str::to_owned)
            .collect();
        for row in &mut rows {
            let id = row["id"].as_str().expect("camera ID");
            let alias = previous
                .get(id)
                .and_then(|v| v.as_str())
                .filter(|s| !reserved.contains(*s))
                .map(str::to_owned)
                .unwrap_or_else(|| {
                    loop {
                        self.next += 1;
                        let candidate = format!("cam{}", self.next);
                        if !reserved.contains(&candidate) {
                            break candidate;
                        }
                    }
                });
            row["alias"] = json!(alias);
        }
        self.rows = rows;
    }

    // Resolve once, before dispatch. An omitted camera still means all cameras
    // for tools that support it. Never guess based on a partial identifier.
    pub fn resolve(&self, args: &mut Value) -> Result<(), Value> {
        let Some(key) = args["camera"].as_str() else {
            return Ok(());
        };
        if self.rows.iter().any(|c| c["id"] == key) {
            return Ok(());
        }
        let matches: Vec<_> = self
            .rows
            .iter()
            .filter(|c| c["alias"] == key || c["name"] == key)
            .collect();
        match matches.as_slice() {
            [row] => {
                args["camera"] = row["id"].clone();
                return Ok(());
            }
            [] => {}
            _ => {
                let aliases: Vec<_> = matches.iter().filter_map(|c| c["alias"].as_str()).collect();
                return Err(
                    json!({"code":"AMBIGUOUS_CAMERA","camera":key,"matching_aliases":aliases,
                    "error":format!("Several cameras share this name. Choose an alias from list_cameras: {}.", aliases.join(", "))}),
                );
            }
        }
        let mut suffixes = self
            .rows
            .iter()
            .filter(|c| c["id"].as_str().is_some_and(|id| id.ends_with(key)));
        let ids: Vec<_> = self.rows.iter().map(|c| &c["id"]).collect();
        let mut error = json!({"code":"UNKNOWN_CAMERA","camera":key,"available_ids":ids,
            "error":"Unknown camera. Use the alias, full ID or exact unique name from list_cameras."});
        if let Some(row) = suffixes.next()
            && suffixes.next().is_none()
        {
            let alias = row["alias"].as_str().unwrap();
            error["suggested_alias"] = json!(alias);
            error["error"] = json!(format!(
                "This looks like a truncated camera ID. Check list_cameras and retry with {alias} if intended."
            ));
        }
        Err(error)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn camera(id: &str, name: &str) -> Value {
        json!({"id":id,"name":name})
    }

    fn lookup(cameras: &Cameras, key: &str) -> Result<Value, Value> {
        let mut args = json!({"camera":key});
        cameras.resolve(&mut args)?;
        Ok(args["camera"].take())
    }

    #[test]
    fn exact_names_and_ids_win_over_suffixes() {
        let cams = Cameras::from(vec![
            camera("000123", "Gate"),
            camera("123", "Gate"),
            camera("555", "cam1"),
        ]);
        assert_eq!(lookup(&cams, "123").unwrap(), "123");
        assert_eq!(lookup(&cams, "cam1").unwrap(), "555");
        assert_eq!(lookup(&cams, "cam2").unwrap(), "000123");
        let err = lookup(&cams, "Gate").unwrap_err();
        assert_eq!(err["code"], "AMBIGUOUS_CAMERA");
        assert_eq!(err["matching_aliases"], json!(["cam2", "cam3"]));
        assert_eq!(lookup(&cams, "gate").unwrap_err()["code"], "UNKNOWN_CAMERA");
        assert!(lookup(&cams, "23").unwrap_err()["suggested_alias"].is_null());
    }

    #[test]
    fn truncated_id_only_suggests_an_alias() {
        let id = "0123456789abcdef0123456789abcdef";
        let cams = Cameras::from(vec![camera(id, "Front")]);
        let err = lookup(&cams, &id[12..]).unwrap_err();
        assert_eq!(err["code"], "UNKNOWN_CAMERA");
        assert_eq!(err["suggested_alias"], "cam1");
        assert!(err["error"].as_str().unwrap().contains("cam1"));
        for key in ["Front", "cam1", id] {
            assert_eq!(lookup(&cams, key).unwrap(), id);
        }
    }

    #[test]
    fn reconnect_preserves_aliases_and_does_not_recycle_them() {
        let mut cams = Cameras::from(vec![camera("cam1", "First"), camera("b", "Second")]);
        assert_eq!(lookup(&cams, "cam1").unwrap(), "cam1");
        assert_eq!(lookup(&cams, "cam3").unwrap(), "b");
        cams.refresh(vec![camera("b", "Renamed"), camera("c", "Third")]);
        assert_eq!(lookup(&cams, "cam3").unwrap(), "b");
        assert_eq!(lookup(&cams, "cam4").unwrap(), "c");
        assert!(lookup(&cams, "cam2").is_err());
    }
}
