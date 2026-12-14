class_name RadioVoice
extends Node

signal queue_drained
signal voice_activity_changed(active: bool)
signal transmission_recorded(sequence: int, line_id: String, quality: float)

## Authored OGG clips only: no runtime TTS or network services.
var player: AudioStreamPlayer
var pending: Array[Dictionary] = []
var live_quality: float = 1.0
var speaking := false
var current_line_seed: int = 0
var last_dropout_slot: int = -1
var current_record: Dictionary = {}
var recording_quality := -1.0
var recording_clean := false

# One threaded request and one ready result at most. Godot cannot abort an
# in-flight ResourceLoader request; obsolete results are collected and ignored.
var loading_path := ""
var ready_path := ""
var ready_stream: AudioStream

func _ready() -> void:
	player = AudioStreamPlayer.new()
	player.bus = "RadioVoice"
	add_child(player)
	player.finished.connect(_finished)

func _process(_delta: float) -> void:
	_poll_preload()
	_prime_next()
	if player == null:
		return
	if player.playing:
		var slot := floori(player.get_playback_position() / 0.22)
		if slot != last_dropout_slot:
			last_dropout_slot = slot
			_refresh_voice_level()
	elif not speaking and not pending.is_empty():
		_next()

func is_busy() -> bool:
	return speaking or not pending.is_empty()

func stop_all() -> void:
	pending.clear()
	ready_path = ""
	ready_stream = null
	current_record.clear()
	recording_clean = false
	if player != null:
		player.stop()
		player.stream = null
	_set_speaking(false)
	last_dropout_slot = -1

func set_signal_quality(value: float) -> void:
	live_quality = clampf(value, 0.0, 1.0)
	if recording_clean and not is_equal_approx(live_quality, recording_quality):
		recording_clean = false
	_refresh_voice_level()

func _refresh_voice_level() -> void:
	if player == null:
		return
	var quality := float(current_record.get("archive_quality", live_quality))
	var level := lerpf(-12.0, -1.0, quality)
	if player.playing and quality < 0.82:
		# Short repeatable dropouts follow playback time, not GHOST identity.
		var slot := floori(player.get_playback_position() / 0.22)
		var pattern := posmod(current_line_seed + slot * 7, 13)
		if pattern < (3 if quality < 0.74 else 1):
			level -= 17.0
	player.volume_db = level

func _clip_path(line_id: String) -> String:
	return "res://content/voices/generated/%s.ogg" % line_id

func enqueue(line_id: String, evidence_sequence: int = -1) -> void:
	# A real transmission always takes priority over archive playback.
	stop_archive()
	var clip := _clip_path(line_id)
	if not ResourceLoader.exists(clip):
		# Transcript-only mode is explicitly supported for development.
		return
	pending.append({"path": clip, "id": line_id, "sequence": evidence_sequence})
	_prime_next()

func play_archive(line_id: String, quality: float) -> bool:
	stop_archive()
	if is_busy() or not line_id.is_valid_identifier() or not is_finite(quality) or quality < 0.82 or quality > 1.0:
		return false
	var clip := _clip_path(line_id)
	if not ResourceLoader.exists(clip):
		return false
	pending.append({"path": clip, "id": line_id, "archive": true, "archive_quality": quality})
	_prime_next()
	return true

func stop_archive() -> void:
	if bool(current_record.get("archive", false)) or (not pending.is_empty() and bool(pending[0].get("archive", false))):
		stop_all()

func _wanted_path() -> String:
	return "" if pending.is_empty() else String(pending[0]["path"])

func _prime_next() -> void:
	var wanted := _wanted_path()
	if wanted.is_empty() or not loading_path.is_empty() or ready_path == wanted:
		return
	ready_path = ""
	ready_stream = null
	if ResourceLoader.load_threaded_request(wanted, "AudioStream") == OK:
		loading_path = wanted
	else:
		# Remember failures too, so a broken file cannot stall the queue.
		ready_path = wanted

func _poll_preload() -> void:
	if loading_path.is_empty():
		return
	var status := ResourceLoader.load_threaded_get_status(loading_path)
	if status == ResourceLoader.THREAD_LOAD_IN_PROGRESS:
		return
	var finished_path := loading_path
	loading_path = ""
	var stream: AudioStream
	if status == ResourceLoader.THREAD_LOAD_LOADED:
		# Only get a completed request; never block the main thread.
		stream = ResourceLoader.load_threaded_get(finished_path) as AudioStream
	elif status == ResourceLoader.THREAD_LOAD_FAILED:
		# Release the completed failed request as well.
		ResourceLoader.load_threaded_get(finished_path)
	if finished_path == _wanted_path():
		ready_path = finished_path
		ready_stream = stream

func _set_speaking(active: bool) -> void:
	if speaking == active:
		return
	speaking = active
	voice_activity_changed.emit(active)

func _finished() -> void:
	var archive := bool(current_record.get("archive", false))
	if not archive and recording_clean:
		transmission_recorded.emit(int(current_record.get("sequence", -1)), String(current_record["id"]), recording_quality)
	current_record.clear()
	recording_clean = false
	if archive:
		_set_speaking(false)
		_refresh_voice_level()
		return
	_next()

func _next() -> void:
	var live_queue := pending.is_empty() or not bool(pending[0].get("archive", false))
	while not pending.is_empty():
		_poll_preload()
		_prime_next()
		if ready_path != _wanted_path():
			# Pending is still busy for the opening gate, but no voice is audible.
			_set_speaking(false)
			return
		var record: Dictionary = pending.pop_front()
		var stream := ready_stream
		ready_path = ""
		ready_stream = null
		if stream == null:
			continue
		current_record = record
		player.stream = stream
		# Receiver updates are authoritative; never restore queue-time quality.
		recording_quality = live_quality
		recording_clean = not bool(record.get("archive", false)) and live_quality >= 0.82 and int(record.get("sequence", -1)) > 0
		var line_id := String(record["id"])
		current_line_seed = 0
		for n in range(line_id.length()):
			current_line_seed = (current_line_seed * 31 + line_id.unicode_at(n)) % 10007
		last_dropout_slot = -1
		_set_speaking(true)
		player.play()
		_refresh_voice_level()
		_prime_next()
		return
	_set_speaking(false)
	if live_queue:
		queue_drained.emit()
