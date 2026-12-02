#!/usr/bin/env python3
"""Write an odd-size RGB16 LinearRaw seam target. Never overwrite an existing path."""
import array
import random
import struct
import sys

w, h, rows = 613, 509, 11
p = lambda fmt, *v: struct.pack('<' + fmt, *v)
fields = {}
def field(tag, kind, fmt, *values):
    fields[tag] = (kind, len(values), p(str(len(values)) + fmt, *values))
def ratios(tag, kind, pairs):
    fields[tag] = (kind, len(pairs), b''.join(p('ii', n, d) for n, d in pairs))
for tag, kind, fmt, value in [(254,4,'I',0),(256,4,'I',w),(257,4,'I',h),(259,3,'H',1),(262,3,'H',34892),
        (274,3,'H',6),(277,3,'H',3),(278,4,'I',rows),(284,3,'H',1),(50778,3,'H',23)]:
    field(tag,kind,fmt,value)
field(258,3,'H',16,16,16); field(50706,1,'B',1,4,0,0); field(50707,1,'B',1,1,0,0)
field(50708,2,'B',*b'Linear seam QA\0'); field(50717,4,'I',65535,65535,65535)
ratios(50718,5,[(1,1)]*2); field(50719,3,'H',0,0); field(50720,3,'H',w,h)
ratios(50721,10,[(v,1000) for v in [1037,0,0,0,1000,0,0,0,1212]])
ratios(50728,5,[(1,1)]*3); field(50829,4,'I',0,0,h,w)
starts = list(range(0,h,rows)); field(279,4,'I',*(min(rows,h-y)*w*6 for y in starts))
field(273,4,'I',*([0]*len(starts)))
def header():
    entries = bytearray(); extra = bytearray(); base = 14 + 12*len(fields)
    for tag, (t,n,b) in sorted(fields.items()):
        v = b.ljust(4,b'\0')
        if len(b) > 4:
            v = p('I',base+len(extra)); extra += b
            if len(extra)%2: extra.append(0)
        entries += p('HHI',tag,t,n) + v
    return b'II' + p('HIH',42,8,len(fields)) + entries + p('I',0) + extra
start = len(header()); field(273,4,'I',*(start+y*w*6 for y in starts))
rng = random.Random(241)
with open(sys.argv[1],'xb') as out:
    out.write(header())
    for y in range(h):
        rgb = array.array('H', (65535 if x % 7 == (y % 7) else rng.randrange(65536) for x in range(w*3)))
        if sys.byteorder != 'little': rgb.byteswap()
        out.write(rgb)
