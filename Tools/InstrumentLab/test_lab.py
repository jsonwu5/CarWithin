from fractions import Fraction
from unittest.mock import AsyncMock, Mock, patch
import asyncio
import io
import json
from struct import pack, unpack_from
import unittest

import av
from PIL import Image
from lab import Lab, PRESETS
from media import KCP, Monitor, RTP
from protocols import aux, control, niu, pxc


def frame(color=120):
    data = io.BytesIO()
    Image.new("L", (480, 272), color).save(data, 'JPEG')
    return data.getvalue()


def h264_frames(size=(320, 240), green=140):
    enc = av.CodecContext.create('libx264', 'w')
    enc.width, enc.height = size
    enc.pix_fmt = 'yuv420p'
    enc.time_base = Fraction(1, 25)
    enc.options = {'preset': 'ultrafast', 'tune': 'zerolatency', 'sc_threshold': '0'}
    for i in range(3):
        image = Image.new('RGB', size, (110+i, green, 50))
        for packet in enc.encode(av.VideoFrame.from_image(image)):
            yield bytes(packet)


class SessionTests(unittest.IsolatedAsyncioTestCase):
    async def test_srs_repeated_start(self):
        self.assertIn(86, PRESETS)
        idr, delta, third = h264_frames((800, 400))
        new_page, next_delta, _ = h264_frames((800, 400), green=220)
        def reader(data):
            r = asyncio.StreamReader()
            r.feed_data(data)
            return r

        for support, restart, failure in [(128, new_page, None), (0, idr, 'supportFunction'),
                                          (128, delta, 'expected IDR'), (128, b'\0\0\1\x65', 'undecodable IDR'),
                                          (128, b'', 'empty frame'), (128, None, 'no 114 reply')]:
            reply = json.dumps({'supportFunction': support}).encode()
            negotiated = pack('<HHIIHHB', 17, 9, 0, 2, 800, 400, 0)
            frames = [idr, delta, third]
            if restart is not None:
                frames.extend([restart, next_delta])
            channels = [
                (10922, control(0x10001) + control(0x10011, reply)),
                (10922, b''.join(control(cmd) for cmd in (0x20001, 0x10041, 0x10451, 0x103e1, 0x201c0))),
                (10921, negotiated + pack('<HHI', 113, 0, 0) * 3),
                (10920, b''.join(pack('<I', len(data)) + data for data in frames)),
            ]
            writes = []
            async def connect(port):
                expected, data = channels.pop(0)
                self.assertEqual(port, expected)
                r = reader(data)
                if port == 10920 and restart is not None:
                    r.feed_eof()
                w = Mock()
                w.write.side_effect = lambda data: writes.append((port, data))
                return r, w

            lab = Mock(preset=86, wire='pxc', width=800, height=400, fps=30, connect=connect)
            lab.monitor = Monitor(lab.log)
            probe = pxc(lab, reader(control(0x70000010)), Mock(drain=AsyncMock()))
            if failure:
                with patch('protocols.SRS_RESTART_TIMEOUT', 0.05), self.assertRaisesRegex(ValueError, failure):
                    await asyncio.wait_for(probe, 2)
                if restart is None:
                    lab.log.assert_any_call('srs_timeout')
                continue
            with self.assertRaises(asyncio.IncompleteReadError):
                await asyncio.wait_for(probe, 2)
            control_packets = [data for port, data in writes if port == 10922]
            self.assertEqual([unpack_from('<I', data)[0] for data in control_packets],
                             [0x10000, 0x10010, 0x20000, 0x10040, 0x10450, 0x103e0, 0x201c1])
            info = json.loads(control_packets[1][16:])
            self.assertEqual((info['channel'], info['sdkVersion'], info['supportFunction'],
                              info['supportLandscapeAdaptive']), ('66660724', '0.9.23.4', 128, True))
            config = next(data for port, data in writes if port == 10921)
            self.assertEqual(unpack_from('<HH', config), (16, 204))
            self.assertEqual(len(config), 8 + 204)
            self.assertEqual(unpack_from('<HHII8xI', config, 8), (800, 400, 0, 2, 4_194_304))
            self.assertEqual([(port, unpack_from('<H', data)[0]) for port, data in writes if port != 10922],
                             [(10921, 16), (10921, 112), (10921, 112)] + [(10920, 114)] * 3 +
                             [(10921, 112)] + [(10920, 114)] * 3)
            self.assertEqual((lab.monitor.frames, lab.monitor.session_frames, lab.monitor.errors), (5, 2, 0))
            # A different page must survive the decoder reset, not just the old IDR.
            self.assertGreater(lab.monitor.reference.getpixel((40, 40)), 150)
            lab.log.assert_any_call('srs_idr')

    async def test_niu_framing_and_errors(self):
        hello = bytes.fromhex('5aa50006050700346896')
        start = bytes.fromhex('5aa5000a050900000000011cd396') + hello * 2
        def packet(data, left):
            return (bytes.fromhex('5aa5') + pack('>H', len(data) + 16)
                    + bytes.fromhex('0305000000000000001001') + pack('>H', left)
                    + data + bytes.fromhex('000096'))
        payload = b'a' * 4096 + b'b'
        valid = packet(payload[:-1], 1) + packet(payload[-1:], 0)
        for data, error in [(valid, None), (valid[:-1] + bytes(1), 'NX tail'),
                            (packet(payload[:-1], 0), 'NX sequence'), (packet(b'a', 1), 'NX sequence')]:
            r = asyncio.StreamReader()
            r.feed_data(start + data)
            r.feed_eof()
            writer = Mock()
            async def flush(): pass
            writer.drain = flush
            lab = Mock()
            if error:
                with self.assertRaisesRegex(ValueError, error):
                    await niu(lab, r, writer)
                lab.monitor.unit.assert_not_called()
            else:
                with self.assertRaises(asyncio.IncompleteReadError):
                    await niu(lab, r, writer)
                lab.monitor.unit.assert_called_once_with(payload)
            writer.write.assert_called_once_with(bytes.fromhex('5aa50003060796'))

    def test_wifi_return_is_passive_and_recorded_once(self):
        out = io.StringIO()
        lab = Lab('127.0.0.1', 38, out)
        lab.phone = '127.0.0.1'
        lab.disconnect = Mock()
        report = dict(ticket=lab.ticket, preset=38, wire='pxc', width=1024, height=516,
                      fps=25, phase='background', protected=False, event='playing', name='500SR')
        for seq in range(3):
            if seq:
                report.update(wifiReturns=1, wifiAbsentMs=20000, wifiBackground=True, wifiAddressChanged=False)
            lab.report(json.dumps(dict(report, seq=seq+1)), (lab.phone, 1234))
        lab.disconnect.assert_not_called()
        self.assertFalse(lab.outage)
        self.assertEqual(out.getvalue().count('"event": "wifi_return"'), 1)
        self.assertIsNotNone(lab.monitor.restore)

    async def test_trace_source_joins_separate_config_and_rejects_wrong_ticket(self):
        lab = Lab('127.0.0.1', 38, io.StringIO())
        lab.phone = '127.0.0.1'
        lab.started.set()
        lab.source = Mock()
        sps, pps, idr, delta = (b'\0\0\0\1\x67a', b'\0\0\1\x68b',
                                b'\0\0\0\1\x65c', b'\0\0\1\x41d')
        for ticket in (b'!'*36, lab.ticket.encode()):
            reader, writer = asyncio.StreamReader(), Mock()
            writer.get_extra_info.return_value = (lab.phone, 12345)
            reader.feed_data(ticket)
            for data in (sps, pps, idr, delta):
                reader.feed_data(pack('>I', len(data)) + data)
            reader.feed_eof()
            await lab.read_source(reader, writer)
            writer.close.assert_called_once()
            if ticket != lab.ticket.encode():
                lab.source.unit.assert_not_called()
        self.assertEqual([c.args[0] for c in lab.source.unit.call_args_list],
                         [sps+pps+idr, delta])
        self.assertFalse(lab.tasks)

    async def test_static_retransmission_does_not_pass_page_check(self):
        lab = Lab('127.0.0.1', 38, io.StringIO())
        before = Image.new("L", (160, 90), 20)
        after = Image.new("L", (160, 90), 150)
        for source, output in ((before, before), (after, before), (after, after)):
            lab.check = (0, before, before)
            lab.source.reference, lab.monitor.reference = source, output
            lab.finish_page_check()
            lab.finish_page_check()
        self.assertEqual((lab.page_trials, lab.page_observed, lab.page_followed), (3, 2, 1))

    async def test_voge_media_heartbeat_between_replies(self):
        reader, writer = asyncio.StreamReader(), io.BytesIO()
        reader.feed_data(control(0x70000000) * 3 + pack('<HHI', 65, 0, 1))
        reader.feed_eof()
        self.assertEqual(await aux((reader, writer), 64), b'')
        self.assertEqual(writer.getvalue(), pack('<HHI', 64, 0, 1))

    async def test_each_outage_requires_fresh_video(self):
        lab = Lab('127.0.0.1', 38, io.StringIO())
        lab.monitor.unit(frame())
        for cycle in (1, 2):
            lab.drop()
            self.assertEqual(lab.cycle, cycle)
            lab.restore(False)
            self.assertIsNone(lab.summary()['resumed_s'])
            self.assertIsNone(lab.summary()['changed_after_restore_s'])
            lab.monitor.unit(frame())
            self.assertIsNotNone(lab.summary()['resumed_s'])
            self.assertIsNone(lab.summary()['changed_after_restore_s'])

    async def test_recovery_requires_frames_before_outage(self):
        lab = Lab('127.0.0.1', 31, io.StringIO())
        lab.drop()
        lab.restore(False)
        lab.monitor.unit(frame())
        self.assertIsNone(lab.summary()['resumed_s'])


class ReceiverTests(unittest.TestCase):
    def setUp(self):
        self.clock = 0.0
        self.m = Monitor(lambda *a, **k: None, now=lambda: self.clock)

    def test_content_and_transport_are_separate(self):
        self.m.negotiated()
        self.assertIn('首帧', self.m.status())
        self.m.unit(frame(0))
        self.assertIn('全黑', self.m.status())
        self.clock = 1
        self.m.unit(frame())
        for t in range(2, 8):
            self.clock = t
            self.m.unit(frame())
        self.assertIn('静止', self.m.status())
        self.clock = 11
        self.assertIn('中断', self.m.status())
        self.m.reset()
        self.m.restore = 11
        self.clock = 12
        self.m.unit(frame(160))
        self.assertEqual(self.m.recovered, 1)
        self.assertIsNone(self.m.motion_recovered)
        self.clock = 13
        self.m.unit(frame(190))
        self.assertEqual(self.m.motion_recovered, 2)

    def test_h264_and_missing_idr(self):
        packets = list(h264_frames())
        self.m.unit(packets[1])
        self.assertEqual(self.m.frames, 0)
        self.m.negotiated()
        for packet in packets:
            self.m.unit(packet)
        self.assertEqual(self.m.frames, 3)

    def test_rtp_sequence_wrap_and_loss(self):
        rtp = RTP(self.m, jpeg=True)
        def send(sn, ts, body, last):
            rtp.input(pack('>BBHI12x', 144, 160 if last else 32, sn, ts)+body)
        jpg = frame()
        send(65535, 10, jpg[:950], False)
        send(0, 10, jpg[950:], True)
        self.assertEqual(self.m.frames, 1)
        send(1, 11, jpg[:950], False)
        send(3, 11, jpg[950:], True)
        self.assertEqual(self.m.drops, 1)
        self.assertEqual(self.m.frames, 1)

    def test_h264_fragment_can_start_with_jpeg_marker(self):
        received = []
        self.m.unit = received.append
        rtp = RTP(self.m)
        for sn, flags, data in [(1, 17, b'abc'), (2, 9, bytes([255, 216]))]:
            rtp.input(pack('>BBHI9xB2x', 144, 32 if sn == 1 else 160, sn, 1, flags)+data)
        self.assertEqual(received, [b'abc'+bytes([255, 216])])
        self.assertEqual(self.m.drops, 0)

    def test_kcp_fragments(self):
        a, b = [], []
        left, right = KCP(17, a.append), KCP(17, b.append)
        try:
            msg = b'x'*1400
            left.lib.ikcp_send(left.conn, msg, len(msg))
            left.tick()
            self.assertGreater(len(a), 1)
            self.assertEqual([v for d in reversed(a) for v in right.input(d)], [msg])
            right.tick()
            self.assertTrue(b)
        finally:
            left.close()
            right.close()

if __name__ == '__main__':
    unittest.main()
