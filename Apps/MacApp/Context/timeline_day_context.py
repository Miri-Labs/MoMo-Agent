"""Per-day timeline ambient context synced read-only from iPhone (weather, sun, exercise)."""
import datetime as _dt
import json
import math
import re
import uuid

MAX_SYNC_ITEMS = 60
MAX_RETAINED_DAYS = 400
MAX_WORKOUTS_PER_DAY = 20
SUN_SOURCES = frozenset({'weatherkit', 'local_noaa'})
DAY_KEY_RE = re.compile(r'^\d{4}-\d{2}-\d{2}$')


def _finite_number(value, label):
    if type(value) not in (int, float) or not math.isfinite(value):
        raise ValueError(f'Invalid {label}')
    return float(value)


def _int_in_range(value, lo, hi, label):
    if type(value) is not int or not lo <= value <= hi:
        raise ValueError(f'Invalid {label}')
    return value


def _validate_item(raw):
    if not isinstance(raw, dict):
        raise ValueError('Invalid timeline day context item')
    day_key = raw.get('day_key')
    if not isinstance(day_key, str) or not DAY_KEY_RE.fullmatch(day_key):
        raise ValueError('Invalid day_key')
    try:
        _dt.date.fromisoformat(day_key)
    except ValueError as exc:
        raise ValueError('Invalid calendar day_key') from exc

    updated_at = _finite_number(raw.get('updated_at'), 'updated_at')
    if not 0 < updated_at < 253402300800:
        raise ValueError('Out-of-range updated_at')
    is_finalized = raw.get('is_finalized')
    if type(is_finalized) is not bool:
        raise ValueError('Invalid is_finalized')

    weather_raw = raw.get('weather')
    weather = None
    if weather_raw is not None:
        if not isinstance(weather_raw, dict):
            raise ValueError('Invalid weather')
        symbol_name = weather_raw.get('symbol_name')
        condition_code = weather_raw.get('condition_code')
        if not isinstance(symbol_name, str) or not 1 <= len(symbol_name) <= 64:
            raise ValueError('Invalid weather symbol_name')
        if not isinstance(condition_code, str) or not 1 <= len(condition_code) <= 64:
            raise ValueError('Invalid weather condition_code')
        high_c = _int_in_range(weather_raw.get('high_celsius'), -100, 100, 'high_celsius')
        low_c = _int_in_range(weather_raw.get('low_celsius'), -100, 100, 'low_celsius')
        if low_c > high_c:
            raise ValueError('low_celsius exceeds high_celsius')
        weather = {
            'symbol_name': symbol_name,
            'condition_code': condition_code,
            'high_celsius': high_c,
            'low_celsius': low_c,
        }

    sun_raw = raw.get('sun')
    sun = None
    if sun_raw is not None:
        if not isinstance(sun_raw, dict):
            raise ValueError('Invalid sun')
        source = sun_raw.get('source')
        if source not in SUN_SOURCES:
            raise ValueError('Invalid sun source')
        sunrise = None
        if sun_raw.get('sunrise') is not None:
            sunrise = _finite_number(sun_raw['sunrise'], 'sunrise')
            if not 0 < sunrise < 253402300800:
                raise ValueError('Out-of-range sunrise')
        sunset = None
        if sun_raw.get('sunset') is not None:
            sunset = _finite_number(sun_raw['sunset'], 'sunset')
            if not 0 < sunset < 253402300800:
                raise ValueError('Out-of-range sunset')
        tz_offset = None
        if sun_raw.get('timezone_offset_seconds') is not None:
            tz_offset = _int_in_range(sun_raw['timezone_offset_seconds'], -64800, 64800, 'timezone_offset_seconds')
        sun = {
            'sunrise': sunrise,
            'sunset': sunset,
            'timezone_offset_seconds': tz_offset,
            'source': source,
        }

    exercise_raw = raw.get('exercise')
    exercise = None
    if exercise_raw is not None:
        if not isinstance(exercise_raw, dict):
            raise ValueError('Invalid exercise')
        total_minutes = _int_in_range(exercise_raw.get('total_minutes'), 0, 1440, 'total_minutes')
        workouts_raw = exercise_raw.get('workouts', [])
        if not isinstance(workouts_raw, list) or len(workouts_raw) > MAX_WORKOUTS_PER_DAY:
            raise ValueError('Invalid exercise workouts')
        workouts = []
        for w_raw in workouts_raw:
            if not isinstance(w_raw, dict):
                raise ValueError('Invalid workout item')
            start_at = _finite_number(w_raw.get('start_at'), 'workout start_at')
            if not 0 < start_at < 253402300800:
                raise ValueError('Out-of-range workout start_at')
            duration_minutes = _int_in_range(w_raw.get('duration_minutes'), 1, 1440, 'workout duration_minutes')
            activity_type = w_raw.get('activity_type')
            if not isinstance(activity_type, str):
                raise ValueError('Invalid workout activity_type')
            activity_type = activity_type.strip()
            if not 1 <= len(activity_type) <= 64:
                raise ValueError('Invalid workout activity_type')
            w_tz = None
            if w_raw.get('timezone_offset_seconds') is not None:
                w_tz = _int_in_range(
                    w_raw['timezone_offset_seconds'],
                    -64800,
                    64800,
                    'workout timezone_offset_seconds',
                )
            workouts.append({
                'start_at': start_at,
                'duration_minutes': duration_minutes,
                'activity_type': activity_type,
                'timezone_offset_seconds': w_tz,
            })
        workouts.sort(key=lambda item: (item['start_at'], item['activity_type'], item['duration_minutes']))
        workout_count = _int_in_range(exercise_raw.get('workout_count', len(workouts)), 0, 200, 'workout_count')
        if total_minutes > 0 or workouts:
            exercise = {
                'total_minutes': total_minutes,
                'workout_count': workout_count,
                'workouts': workouts,
            }

    return {
        'day_key': day_key,
        'weather': weather,
        'sun': sun,
        'exercise': exercise,
        'updated_at': updated_at,
        'is_finalized': is_finalized,
    }


def sync_timeline_day_contexts(store, payload):
    if not isinstance(payload, dict):
        raise ValueError('Invalid timeline day context payload')
    raw_device_id = payload.get('device_id')
    if not isinstance(raw_device_id, str):
        raise ValueError('Invalid device_id')
    device = str(uuid.UUID(raw_device_id))
    items = payload.get('items')
    if not isinstance(items, list) or len(items) > MAX_SYNC_ITEMS:
        raise ValueError('Invalid timeline day context items')

    normalized = []
    seen_days = set()
    for raw in items:
        item = _validate_item(raw)
        if item['day_key'] in seen_days:
            raise ValueError('Duplicate day_key in timeline day context batch')
        seen_days.add(item['day_key'])
        normalized.append(item)

    stored = 0
    with store.write():
        for item in normalized:
            day_key = item['day_key']
            existing = store.db.execute(
                'SELECT updated_at, is_finalized FROM timeline_day_contexts WHERE day_key=?',
                (day_key,),
            ).fetchone()
            if existing is not None:
                if existing['is_finalized'] and not item['is_finalized']:
                    continue
                if existing['updated_at'] > item['updated_at'] and bool(existing['is_finalized']) == item['is_finalized']:
                    continue
            encoded = json.dumps(item, sort_keys=True, separators=(',', ':'), ensure_ascii=False)
            store.db.execute(
                'INSERT OR REPLACE INTO timeline_day_contexts(day_key, device_id, payload, updated_at, is_finalized) VALUES (?,?,?,?,?)',
                (day_key, device, encoded, item['updated_at'], int(item['is_finalized'])),
            )
            stored += 1
        store.db.execute(
            '''DELETE FROM timeline_day_contexts
               WHERE day_key NOT IN (
                   SELECT day_key FROM timeline_day_contexts ORDER BY day_key DESC LIMIT ?
               )''',
            (MAX_RETAINED_DAYS,),
        )
    return {'stored': stored}


def read_timeline_day_contexts(store, limit=90):
    if type(limit) is not int or not 1 <= limit <= MAX_RETAINED_DAYS:
        raise ValueError('Invalid timeline day context limit')
    rows = store.db.execute(
        'SELECT payload FROM timeline_day_contexts ORDER BY day_key DESC LIMIT ?',
        (limit,),
    ).fetchall()
    items = []
    for row in rows:
        try:
            doc = json.loads(row['payload'])
        except (TypeError, ValueError):
            continue
        if isinstance(doc, dict) and isinstance(doc.get('exercise'), dict):
            doc['exercise'].setdefault('workouts', [])
        items.append(doc)
    return {'items': items}
