extends SceneTree

## After importing project resources:
## godot --headless --path . --script res://tests/scenario/run_radio_recordings.gd
var failures := PackedStringArray()
var recorded: Array[int] = []
var drains := 0

func _init() -> void:
	call_deferred("_run")

func _check(condition: bool, label: String) -> void:
	if not condition:
		failures.append(label)
		printerr("FAIL: " + label)

func _wait_for_line(voice: RadioVoice, id: String) -> bool:
	var deadline := Time.get_ticks_msec() + 5000
	while Time.get_ticks_msec() < deadline:
		if voice.speaking and String(voice.current_record.get("id", "")) == id:
			return true
		await process_frame
	return false

func _finish_clip(voice: RadioVoice) -> void:
	# Simulate the AudioStreamPlayer.finished boundary without waiting for
	# the entire authored recording in the headless audio driver.
	voice.player.stop()
	voice._finished()

func _run() -> void:
	var state := ScenarioState.new()
	root.add_child(state)
	state.reset_run()
	state.record_evidence("TRANSMISSION", "C01", "[C01_OPEN] Hello [unreadable]", "A", "ECHO", "", 0.65, 1)
	state.record_evidence("STATION", "C01", "Recovered reception for C01_OPEN: secret")
	state.record_evidence("TRANSMISSION", "C01", "[C01_AUTH] river", "A", "ECHO", "", 0.92, 3)
	var copies := state.transmission_records()
	_check(copies.size() == 2, "Only transmission observations can be compared")
	_check(String(copies[0]["statement"]) == "[C01_OPEN] Hello [unreadable]", "Original partial copy is immutable")
	_check(not copies[0].has("verified") and not copies[0].has("claimed"), "Comparison excludes hidden state")
	state.mark_transmission_audio(1, "C01_OPEN", 0.95)
	_check(not state.transmission_record(1).has("audio_line"), "Partial text never unlocks authored audio")
	state.mark_transmission_audio(3, "C01_OPEN", 0.95)
	_check(not state.transmission_record(3).has("audio_line"), "Wrong recording ID is rejected")
	state.mark_transmission_audio(3, "C01_AUTH", 0.65)
	_check(not state.transmission_record(3).has("audio_line"), "Weak playback is not replayable")
	state.mark_transmission_audio(3, "C01_AUTH", 0.92)
	_check(state.transmission_record(3).has("audio_line"), "Completed clear recording can be archived")
	var copy := state.transmission_record(1)
	copy["statement"] = "changed"
	_check(String(state.transmission_record(1)["statement"]) != "changed", "Comparison returns a copy")
	var snapshot := state.snapshot()
	_check(state.restore_snapshot(snapshot), "Recording metadata survives checkpoint restore")
	_check(is_equal_approx(float(state.transmission_record(3)["audio_quality"]), 0.92), "Replay retains original quality")
	var invalid := state.snapshot()
	invalid["evidence_events"][2]["audio_quality"] = 2.0
	_check(not state.restore_snapshot(invalid), "Invalid saved replay quality is rejected")
	var legacy := state.snapshot()
	for event in legacy["evidence_events"]:
		for key in ["rx_quality", "rx_tier", "audio_line", "audio_quality"]:
			event.erase(key)
	_check(state.restore_snapshot(legacy), "Legacy evidence without reception metadata remains readable")
	_check(not state.transmission_record(3).has("audio_line"), "Legacy evidence does not unlock audio")

	var voice := RadioVoice.new()
	root.add_child(voice)
	voice.transmission_recorded.connect(func(sequence: int, _id: String, _quality: float) -> void: recorded.append(sequence))
	voice.queue_drained.connect(func() -> void: drains += 1)
	voice.set_signal_quality(0.95)
	voice.enqueue("C01_OPEN", 1)
	voice.enqueue("C01_AUTH", 3)
	_check(voice.is_busy(), "Pending asynchronous audio keeps the opening gate busy")
	if await _wait_for_line(voice, "C01_OPEN"):
		voice.set_signal_quality(0.60)
		_finish_clip(voice)
		if await _wait_for_line(voice, "C01_AUTH"):
			_check(is_equal_approx(voice.live_quality, 0.60), "Starting queued clip retains the latest receiver quality")
			_check(voice.player.volume_db <= lerpf(-12.0, -1.0, 0.60) + 0.01, "Queued audio uses current signal attenuation")
			_finish_clip(voice)
			_check(drains == 1 and not voice.is_busy(), "Live queue drains exactly once")
		else:
			_check(false, "Second voice clip loads")
		_check(recorded.is_empty(), "Changed or weak reception is not archived")
	else:
		_check(false, "First voice clip loads asynchronously")
	voice.stop_all()
	voice.set_signal_quality(0.95)
	voice.enqueue("C01_OPEN", 5)
	if await _wait_for_line(voice, "C01_OPEN"):
		_finish_clip(voice)
		_check(recorded.has(5), "Unchanged clear playback reports completed recording")
	else:
		_check(false, "Clear recording loads")
	voice.stop_all()
	voice.enqueue("C01_REPEAT", 6)
	voice.stop_all()
	voice.enqueue("C01_AUTH", 7)
	if await _wait_for_line(voice, "C01_AUTH"):
		_check(not recorded.has(6), "Cancelled preload cannot become an archive recording")
	else:
		_check(false, "New channel can play after an obsolete preload")
	voice.stop_all()
	_check(not voice.is_busy(), "Signal loss clears pending and active playback")
	voice.enqueue("NO_SUCH_RECORDING")
	_check(not voice.is_busy(), "Missing clip preserves transcript-only fallback")
	_check(not voice.play_archive("C01_AUTH", 0.60), "Replay refuses incomplete/weak reception")
	_check(voice.play_archive("C01_AUTH", 0.92), "Clear archive playback can be requested")
	if await _wait_for_line(voice, "C01_AUTH"):
		voice.set_signal_quality(0.40)
		_check(is_equal_approx(voice.player.volume_db, lerpf(-12.0, -1.0, 0.92)), "Replay uses captured quality without changing receiver")
		_check(is_equal_approx(voice.live_quality, 0.40), "Archive does not override live tuning")
		var before := drains
		_finish_clip(voice)
		_check(drains == before, "Archive completion never advances the live opening gate")
	else:
		_check(false, "Archive clip loads")
	voice.stop_all()
	voice.play_archive("C01_AUTH", 0.92)
	voice.enqueue("C01_OPEN", 8)
	if await _wait_for_line(voice, "C01_OPEN"):
		_check(not bool(voice.current_record.get("archive", false)), "Live transmission preempts replay")
	else:
		_check(false, "Live transmission loads after replay cancellation")
	voice.stop_all()
	if failures.is_empty():
		print("PASS: radio queue, reception quality and recording comparison")
		quit(0)
	else:
		quit(1)
