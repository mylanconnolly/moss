# Independent reference for lib/wpa.zig's tests: the access point's side
# of a WPA2-PSK handshake, with hashlib/hmac and openssl's key wrap.
import hashlib, hmac, struct, subprocess
def prf(key, label, data, n):
    out=b''; i=0
    while len(out)<n:
        out+=hmac.new(key, label+b'\0'+data+bytes([i]), hashlib.sha1).digest(); i+=1
    return out[:n]
def ecb(kek, block):
    return subprocess.run(['openssl','enc','-aes-128-ecb','-nopad','-K',kek.hex()],input=block,capture_output=True,check=True).stdout
def wrap(kek, plain):
    n=len(plain)//8; a=bytes([0xa6]*8); r=[plain[i*8:i*8+8] for i in range(n)]
    for j in range(6):
        for i in range(n):
            o=ecb(kek,a+r[i]); t=n*j+i+1
            a=(int.from_bytes(o[:8],'big')^t).to_bytes(8,'big'); r[i]=o[8:]
    return a+b''.join(r)
assert wrap(bytes(range(16)),bytes.fromhex('00112233445566778899AABBCCDDEEFF')).hex()=='1fa68b0a8112b447aef34bd8fb5a7b829d3e862371d2cfe5'
def frame(info, keylen, replay, nonce, rsc, data, kck):
    body=bytes([2])+struct.pack('>HHQ',info,keylen,replay)+nonce+bytes(16)+rsc+bytes(8)+bytes(16)+struct.pack('>H',len(data))+data
    f=bytes([2,3])+struct.pack('>H',len(body))+body
    if kck:
        mic=hmac.new(kck,f,hashlib.sha1).digest()[:16]
        f=f[:81]+mic+f[97:]
    return f
def sta_frame(info, replay, nonce, data, kck):
    body=bytes([2])+struct.pack('>HHQ',info,0,replay)+nonce+bytes(16)+bytes(8)+bytes(8)+bytes(16)+struct.pack('>H',len(data))+data
    f=bytes([1,3])+struct.pack('>H',len(body))+body
    mic=hmac.new(kck,f,hashlib.sha1).digest()[:16]
    return f[:81]+mic+f[97:]
def pad(kd):
    if len(kd)%8 or len(kd)<16:
        kd+=b'\xdd'
        while len(kd)%8 or len(kd)<16: kd+=b'\0'
    return kd
def c(name,b): print('const %s = "%s";'%(name,b.hex()))
pmk=hashlib.pbkdf2_hmac('sha1',b'correct horse battery',b'moss-test-ap',4096,32)
c('ref_pmk',pmk)
c('ref_pmk_ieee',hashlib.pbkdf2_hmac('sha1',b'password',b'IEEE',4096,32))
aa=bytes.fromhex('02aabbccdd01'); spa=bytes.fromhex('2ccf67010203')
an=bytes(range(0x40,0x60)); sn=bytes(range(0xa0,0xc0))
ptk=prf(pmk,b'Pairwise key expansion',min(aa,spa)+max(aa,spa)+min(an,sn)+max(an,sn),48)
kck,kek,tk=ptk[:16],ptk[16:32],ptk[32:48]
c('ref_tk',tk)
rsn=bytes.fromhex('30140100000fac040100000fac040100000fac020000')
ap_rsn=bytes.fromhex('30140100000fac040100000fac040100000fac020c00')
gtk=bytes(range(0x10,0x20)); gtk2=bytes(range(0x70,0x80))
c('ref_m1',frame(0x008a,16,1,an,bytes(8),b'',None))
c('ref_m2',sta_frame(0x010a,1,sn,rsn,kck))
kd=pad(ap_rsn+bytes([0xdd,22,0,0x0f,0xac,1,0x01,0])+gtk)
c('ref_m3',frame(0x13ca,16,2,an,bytes.fromhex('0907050301000000'),wrap(kek,kd),kck))
c('ref_m4',sta_frame(0x030a,2,bytes(32),b'',kck))
kd=pad(bytes([0xdd,22,0,0x0f,0xac,1,0x02,0])+gtk2)
c('ref_g1',frame(0x1382,16,3,bytes(32),bytes.fromhex('0100000000000000'),wrap(kek,kd),kck))
c('ref_g2',sta_frame(0x0302,3,bytes(32),b'',kck))
c('ref_ap_rsn',ap_rsn)
