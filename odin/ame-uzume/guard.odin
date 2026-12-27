// ame-uzume guard: Bluetooth のヘッドホンが切れても、スピーカーから大きな音が出ないようにする。
//
// 切れたのを見てから消音したのでは、一瞬は音が漏れる。そこで、Bluetooth で聴いている間に、ほかの出力先を先に消音しておく。
// 切れると音はそこへ移るが、もう消音なので鳴らない。自分でスピーカーに切り替えたときは、消音を解く。
//
//   出る行: bt = 守っている / lost = 切れた(移った先は消音のまま)/ speaker = 自分で切り替えた(消音を解いた)
//           streams <数> = いま音を流しているもの(止めているものは数えない)
//   ame-uzume guard --watch     消音はせず、知らせるだけ
package main

import "core:fmt"
import "core:strings"
import "core:time"

Guard_Sink :: struct {
	name:     [256]u8,
	name_len: int,
	muted:    bool,
}
Guard_List :: struct {
	d: [MAX_DEVS]Guard_Sink,
	n: int,
}

on_guard_sink :: proc "c" (_: rawptr, info: ^Sink_Info, eol: i32, ud: rawptr) {
	if eol != 0 || info == nil do return
	l := cast(^Guard_List)ud
	if l.n >= MAX_DEVS do return
	d := &l.d[l.n]
	d.name_len = copy_c(d.name[:], info.name)
	d.muted = info.mute != 0
	l.n += 1
}

// pa_sink_input_info の、止めている(corked)かどうかまで(PulseAudio 1.0 から変わっていない)
Stream_Full :: struct {
	index:           u32,
	name:            cstring,
	owner_module:    u32,
	client:          u32,
	sink:            u32,
	spec:            Sample_Spec,
	cmap:            Channel_Map,
	volume:          CVolume,
	buffer_usec:     u64,
	sink_usec:       u64,
	resample_method: cstring,
	driver:          cstring,
	mute:            i32,
	proplist:        rawptr,
	corked:          i32,
}

on_guard_stream :: proc "c" (_: rawptr, info: ^Stream_Info, eol: i32, ud: rawptr) {
	if eol != 0 || info == nil do return
	if (cast(^Stream_Full)info).corked == 0 do (cast(^int)ud)^ += 1
}

is_bt :: proc(name: string) -> bool {
	return strings.has_prefix(name, "bluez_")
}

Guard_Act :: enum {
	Nothing,
	Protect, // Bluetooth で聴いている
	Lost, // Bluetooth が切れて、ほかへ移った
	Chosen, // Bluetooth はつながったまま、ほかを選んだ
}

/// was = 前の既定の出力、now = 今の既定の出力、was_alive = 前の出力がまだあるか
guard_act :: proc(was, now: string, was_alive: bool) -> Guard_Act {
	if now == "" do return .Nothing // 音の仕組みの再起動の途中など
	if is_bt(now) do return .Protect
	if !is_bt(was) do return .Nothing
	return was_alive ? .Chosen : .Lost
}

guard_read :: proc(l: ^Guard_List, d: ^Defaults) {
	l^ = {}
	d^ = {}
	cb := cast(Dev_Cb)on_guard_sink
	wait(pad.get_sink_list(ctx, cb, l))
	wait(pad.get_server_info(ctx, on_server, d))
}

guard_has :: proc(l: ^Guard_List, name: string) -> bool {
	for i in 0 ..< l.n do if string(l.d[i].name[:l.d[i].name_len]) == name do return true
	return false
}

guard_mute :: proc(name: string, m: bool) -> bool {
	done := false
	c := strings.clone_to_cstring(name, context.temp_allocator)
	return wait(pa.set_sink_mute_by_name(ctx, c, i32(m), ok_flag, &done)) && done
}

guard :: proc(mute: bool) -> bool {
	streams := 0
	l: Guard_List
	d: Defaults
	was_buf: [256]u8
	was := ""
	// この回で消音したもの。その後に人が解いたら、もう消音し直さない
	held: Guard_List
	pa.set_subscribe_callback(ctx, on_event, nil)
	wait(pa.subscribe(ctx, 0x1 | 0x4 | 0x80, nil, nil)) // シンク・流れている音・サーバ
	changed = true
	for {
		if !changed {
			if pa.mainloop_iterate(ml, 1, nil) < 0 do return false // 音の口が落ちた
			continue
		}
		changed = false
		free_all(context.temp_allocator)
		n := 0
		wait(pad.get_sink_inputs(ctx, on_guard_stream, &n))
		if n != streams {
			streams = n
			fmt.println("streams", n)
		}
		guard_read(&l, &d)
		now := string(d.sink[:d.sink_len])
		act := guard_act(was, now, guard_has(&l, was))
		if act == .Chosen {
			// 切れる途中で、前の出力がまだ残って見えただけかもしれない
			time.sleep(300 * time.Millisecond)
			guard_read(&l, &d)
			now = string(d.sink[:d.sink_len])
			act = guard_act(was, now, guard_has(&l, was))
		}
		switch act {
		case .Nothing:
			if now == "" do continue
		case .Protect:
			if !is_bt(was) {
				held = {}
				fmt.println("bt")
			}
			for i in 0 ..< l.n {
				s := &l.d[i]
				name := string(s.name[:s.name_len])
				if is_bt(name) || guard_has(&held, name) || held.n >= MAX_DEVS do continue
				if mute && !s.muted do guard_mute(name, true)
				held.d[held.n] = s^
				held.n += 1
			}
		case .Lost:
			// ふつうはもう消音になっている(つないだ直後に切れたときのために、もう一度)
			if mute do guard_mute(now, true)
			fmt.println("lost")
		case .Chosen:
			if mute do guard_mute(now, false)
			fmt.println("speaker")
		}
		was = string(was_buf[:copy(was_buf[:], now)])
	}
}
