"""Translate documented CLI quota windows, never return raw account records."""
from datetime import datetime, timezone
from math import isfinite
import re


def window(key, label, kind, used, reset):
    if (not key.strip() or not label.strip() or type(used) not in (int, float)
            or not 0 <= used <= 100 or not isfinite(used)):
        return None
    out = {"id": key.strip(), "kind": kind, "label": label.strip(), "usedPercent": round(used, 3)}
    try:
        if isinstance(reset, str):
            moment = datetime.fromisoformat(reset.replace("Z", "+00:00"))
        else:
            moment = datetime.fromtimestamp(reset, timezone.utc)
        if moment.tzinfo and moment.timestamp() > 0:
            out["resetsAt"] = moment.astimezone(timezone.utc).isoformat().replace("+00:00", "Z")
    except (TypeError, OverflowError, ValueError, OSError):
        pass
    return out


def windows(provider, data):
    result = []
    if provider == "codex":
        groups = data.get("rateLimitsByLimitId") or {"codex": data.get("rateLimits") or {}}
        for key, limits in groups.items():
            for slot in ("primary", "secondary"):
                value = limits.get(slot) or {}
                minutes = value.get("windowDurationMins")
                kind, label = {300: ("session", "5h"), 10080: ("weekly", "Weekly")}.get(
                    minutes, ("other", f"{minutes}m" if minutes else slot))
                result.append(window(f"{key}-{slot}", f"{key} {label}", kind,
                                     value.get("usedPercent"), value.get("resetsAt")))
    elif provider == "claude" and data.get("rate_limits_available"):
        limits = data.get("rate_limits") or {}
        for key, kind in (("five_hour", "session"), ("seven_day", "weekly")):
            value = limits.get(key) or {}
            result.append(window(key, "5h" if kind == "session" else "Weekly", kind,
                                 value.get("utilization"), value.get("resets_at")))
        for row in limits.get("model_scoped") or []:
            label = (row.get("display_name") or "").strip()
            if label:
                key = "seven_day_" + re.sub("[^a-z0-9]+", "_", label.lower())
                result.append(window(key, "Weekly · " + label, "weekly",
                                     row.get("utilization"), row.get("resets_at")))
        extra = limits.get("extra_usage") or {}
        if extra.get("is_enabled") and extra.get("monthly_limit") != 0:
            result.append(window("monthly_spend", "Monthly spend", "monthly", extra.get("utilization"), None))
    elif provider == "agy" and data.get("status") == "SUCCESS":
        for i, group in enumerate(data["command"]["data"]["groups"]):
            for bucket in group.get("buckets", []):
                fraction = bucket.get("remaining_fraction")
                if type(fraction) not in (int, float) or not 0 <= fraction <= 1:
                    continue
                period = bucket.get("window", "")
                kind = {"5h": "session", "weekly": "weekly"}.get(period, "other")
                label = " ".join(filter(None, [group.get("name"), bucket.get("name") or period]))
                result.append(window(f"{i}-{bucket['id']}", label or period or bucket["id"],
                                     kind, (1 - fraction) * 100, bucket.get("reset_time")))
    return [w for w in result if w is not None]
