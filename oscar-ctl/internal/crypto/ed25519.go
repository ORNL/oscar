package crypto

import (
	"crypto/ed25519"
	"crypto/sha512"
	"crypto/x509"
	"encoding/base64"
	"encoding/pem"
	"errors"
	"fmt"
	"hash"
	"io"
	"math/big"
	"os"
	"strings"
)

const (
	// MaxEd25519BundleKeys matches release.yml and oscar-installer-lib.py key-bundle cap.
	MaxEd25519BundleKeys = 16
	streamChunkBytes     = 1024 * 1024
)

var (
	edP        *big.Int
	edL        *big.Int
	edD        *big.Int
	edI        *big.Int
	edPPlus3D8 *big.Int
	edBase     edPoint
)

type edPoint struct {
	x, y, z, t *big.Int
}

func init() {
	// p = 2^255 - 19
	edP = new(big.Int).Lsh(big.NewInt(1), 255)
	edP.Sub(edP, big.NewInt(19))

	// L = 2^252 + 27742317777372353535851937790883648493
	edL = new(big.Int).Lsh(big.NewInt(1), 252)
	lOffset, ok := new(big.Int).SetString("27742317777372353535851937790883648493", 10)
	if !ok {
		panic("invalid ed25519 group order constant")
	}
	edL.Add(edL, lOffset)

	// d = -121665 * inv(121666) mod p
	inv121666 := new(big.Int).ModInverse(big.NewInt(121666), edP)
	edD = new(big.Int).Mul(big.NewInt(-121665), inv121666)
	edD.Mod(edD, edP)

	// I = 2^((p-1)/4) mod p
	expI := new(big.Int).Sub(edP, big.NewInt(1))
	expI.Rsh(expI, 2)
	edI = new(big.Int).Exp(big.NewInt(2), expI, edP)

	// (p + 3) / 8
	edPPlus3D8 = new(big.Int).Add(edP, big.NewInt(3))
	edPPlus3D8.Rsh(edPPlus3D8, 3)

	// Base point B: y = 4 * inv(5) mod p, positive (even) x
	inv5 := new(big.Int).ModInverse(big.NewInt(5), edP)
	by := new(big.Int).Mul(big.NewInt(4), inv5)
	by.Mod(by, edP)
	bx, err := edXRecover(by)
	if err != nil {
		panic("failed to derive ed25519 base point: " + err.Error())
	}
	if bx.Bit(0) != 0 {
		bx.Sub(edP, bx)
	}
	bt := new(big.Int).Mul(bx, by)
	bt.Mod(bt, edP)
	edBase = edPoint{x: bx, y: by, z: big.NewInt(1), t: bt}
}

func modP(v *big.Int) *big.Int {
	return v.Mod(v, edP)
}

func edXRecover(y *big.Int) (*big.Int, error) {
	// xx = (y^2 - 1) * inv(d*y^2 + 1) mod p
	y2 := modP(new(big.Int).Mul(y, y))
	num := modP(new(big.Int).Sub(y2, big.NewInt(1)))
	den := modP(new(big.Int).Add(new(big.Int).Mul(edD, y2), big.NewInt(1)))
	invDen := new(big.Int).ModInverse(den, edP)
	if invDen == nil {
		return nil, errors.New("ed25519: non-invertible denominator")
	}
	xx := modP(new(big.Int).Mul(num, invDen))

	x := new(big.Int).Exp(xx, edPPlus3D8, edP)
	x2 := modP(new(big.Int).Mul(x, x))
	if x2.Cmp(xx) != 0 {
		x = modP(new(big.Int).Mul(x, edI))
		x2 = modP(new(big.Int).Mul(x, x))
		if x2.Cmp(xx) != 0 {
			return nil, errors.New("ed25519: invalid point encoding (no square root)")
		}
	}
	if x.Bit(0) != 0 {
		x = new(big.Int).Sub(edP, x)
	}
	return x, nil
}

func edDecodePoint(raw []byte) (edPoint, error) {
	if len(raw) != ed25519.PublicKeySize {
		return edPoint{}, fmt.Errorf("ed25519: encoded point must be %d bytes, got %d", ed25519.PublicKeySize, len(raw))
	}
	// Little-endian decode with sign bit in bit 255
	var be [32]byte
	for i := range 32 {
		be[31-i] = raw[i]
	}
	sign := (be[0] >> 7) & 1
	be[0] &^= 0x80
	y := new(big.Int).SetBytes(be[:])
	if y.Cmp(edP) >= 0 {
		return edPoint{}, errors.New("ed25519: point y >= p")
	}
	x, err := edXRecover(y)
	if err != nil {
		return edPoint{}, err
	}
	if x.Sign() == 0 && sign == 1 {
		return edPoint{}, errors.New("ed25519: non-canonical negative zero x")
	}
	if uint(x.Bit(0)) != uint(sign) {
		x = new(big.Int).Sub(edP, x)
	}
	t := modP(new(big.Int).Mul(x, y))
	return edPoint{x: x, y: y, z: big.NewInt(1), t: t}, nil
}

func edPointAdd(p1, p2 edPoint) edPoint {
	a := modP(new(big.Int).Mul(new(big.Int).Sub(p1.y, p1.x), new(big.Int).Sub(p2.y, p2.x)))
	b := modP(new(big.Int).Mul(new(big.Int).Add(p1.y, p1.x), new(big.Int).Add(p2.y, p2.x)))
	c := modP(new(big.Int).Mul(new(big.Int).Mul(big.NewInt(2), edD), new(big.Int).Mul(p1.t, p2.t)))
	d := modP(new(big.Int).Mul(big.NewInt(2), new(big.Int).Mul(p1.z, p2.z)))
	e := modP(new(big.Int).Sub(b, a))
	f := modP(new(big.Int).Sub(d, c))
	g := modP(new(big.Int).Add(d, c))
	h := modP(new(big.Int).Add(b, a))
	return edPoint{
		x: modP(new(big.Int).Mul(e, f)),
		y: modP(new(big.Int).Mul(g, h)),
		z: modP(new(big.Int).Mul(f, g)),
		t: modP(new(big.Int).Mul(e, h)),
	}
}

func edScalarMult(pt edPoint, e *big.Int) edPoint {
	q := edPoint{x: big.NewInt(0), y: big.NewInt(1), z: big.NewInt(1), t: big.NewInt(0)}
	cur := pt
	for i := range e.BitLen() {
		if e.Bit(i) == 1 {
			q = edPointAdd(q, cur)
		}
		cur = edPointAdd(cur, cur)
	}
	return q
}

func edPointsEqual(p1, p2 edPoint) bool {
	lhsX := modP(new(big.Int).Mul(p1.x, p2.z))
	rhsX := modP(new(big.Int).Mul(p2.x, p1.z))
	if lhsX.Cmp(rhsX) != 0 {
		return false
	}
	lhsY := modP(new(big.Int).Mul(p1.y, p2.z))
	rhsY := modP(new(big.Int).Mul(p2.y, p1.z))
	return lhsY.Cmp(rhsY) == 0
}

func bigIntFromLE(le []byte) *big.Int {
	be := make([]byte, len(le))
	for i := range le {
		be[len(le)-1-i] = le[i]
	}
	return new(big.Int).SetBytes(be)
}

// ParseEd25519PEMPubKeys parses 1..16 RFC 8410 Ed25519 SPKI PUBLIC KEY PEM blocks.
func ParseEd25519PEMPubKeys(pemData []byte) ([]ed25519.PublicKey, error) {
	if len(pemData) == 0 {
		return nil, errors.New("empty Ed25519 public key bundle")
	}
	var keys []ed25519.PublicKey
	rest := pemData
	for {
		var blk *pem.Block
		blk, rest = pem.Decode(rest)
		if blk == nil {
			break
		}
		if blk.Type != "PUBLIC KEY" {
			return nil, fmt.Errorf("unexpected PEM block type %q (expected PUBLIC KEY)", blk.Type)
		}
		if len(keys) >= MaxEd25519BundleKeys {
			return nil, fmt.Errorf("refused key bundle with more than %d keys", MaxEd25519BundleKeys)
		}
		parsed, err := x509.ParsePKIXPublicKey(blk.Bytes)
		if err != nil {
			return nil, fmt.Errorf("invalid PKIX public key in PEM bundle: %w", err)
		}
		pub, ok := parsed.(ed25519.PublicKey)
		if !ok || len(pub) != ed25519.PublicKeySize {
			return nil, errors.New("unsupported non-Ed25519 public key in PEM bundle")
		}
		keys = append(keys, pub)
	}
	if len(keys) == 0 {
		return nil, errors.New("no valid PEM PUBLIC KEY block found")
	}
	if strings.TrimSpace(string(rest)) != "" {
		return nil, errors.New("trailing non-PEM data found in Ed25519 public key bundle")
	}
	return keys, nil
}

// ParseEd25519PEMPubKeyFile reads and parses a PEM public key bundle file.
func ParseEd25519PEMPubKeyFile(pemPath string) ([]ed25519.PublicKey, error) {
	fi, err := os.Lstat(pemPath)
	if err != nil {
		return nil, err
	}
	if !fi.Mode().IsRegular() {
		return nil, fmt.Errorf("Ed25519 public key path is not a regular file: %s", pemPath)
	}
	data, err := os.ReadFile(pemPath)
	if err != nil {
		return nil, err
	}
	return ParseEd25519PEMPubKeys(data)
}

// ParseEd25519Signature accepts either a raw 64-byte signature or ASCII base64-encoded 64-byte signature.
func ParseEd25519Signature(raw []byte) ([]byte, error) {
	if len(raw) == ed25519.SignatureSize {
		out := make([]byte, ed25519.SignatureSize)
		copy(out, raw)
		return out, nil
	}
	trimmed := strings.TrimSpace(string(raw))
	if trimmed == "" {
		return nil, errors.New("empty Ed25519 signature")
	}
	decoded, err := base64.StdEncoding.DecodeString(trimmed)
	if err != nil {
		return nil, fmt.Errorf("invalid Ed25519 signature encoding: %w", err)
	}
	if len(decoded) != ed25519.SignatureSize {
		return nil, fmt.Errorf("invalid Ed25519 signature length: %d bytes", len(decoded))
	}
	return decoded, nil
}

// VerifyEd25519Stream verifies a detached RFC 8032 PureEd25519 signature against 1..16
// public keys in a single O(1)-RAM streaming pass over r (safe for ~2 GiB release bundles).
// Returns (true, matchedKeyIndex, nil) on valid signature, or (false, -1, nil) on mismatch.
func VerifyEd25519Stream(r io.Reader, sig []byte, pubKeys []ed25519.PublicKey) (bool, int, error) {
	if len(pubKeys) == 0 || len(pubKeys) > MaxEd25519BundleKeys {
		return false, -1, fmt.Errorf("invalid key count %d (expected 1..%d)", len(pubKeys), MaxEd25519BundleKeys)
	}
	parsedSig, err := ParseEd25519Signature(sig)
	if err != nil {
		return false, -1, err
	}
	rBytes := parsedSig[:32]
	sInt := bigIntFromLE(parsedSig[32:])
	if sInt.Cmp(edL) >= 0 {
		return false, -1, nil
	}
	rPt, err := edDecodePoint(rBytes)
	if err != nil {
		return false, -1, nil
	}

	hashers := make([]hash.Hash, len(pubKeys))
	writers := make([]io.Writer, len(pubKeys))
	for i, pk := range pubKeys {
		if len(pk) != ed25519.PublicKeySize {
			return false, -1, fmt.Errorf("public key #%d has invalid length %d", i, len(pk))
		}
		h := sha512.New()
		h.Write(rBytes)
		h.Write(pk)
		hashers[i] = h
		writers[i] = h
	}

	buf := make([]byte, streamChunkBytes)
	if _, err := io.CopyBuffer(io.MultiWriter(writers...), r, buf); err != nil {
		return false, -1, err
	}

	sbPt := edScalarMult(edBase, sInt)
	for i, pk := range pubKeys {
		aPt, err := edDecodePoint(pk)
		if err != nil {
			continue
		}
		kInt := bigIntFromLE(hashers[i].Sum(nil))
		kInt.Mod(kInt, edL)
		rhs := edPointAdd(rPt, edScalarMult(aPt, kInt))
		if edPointsEqual(sbPt, rhs) {
			return true, i, nil
		}
	}
	return false, -1, nil
}

// VerifyEd25519File verifies a file on disk against a detached signature file and PEM pubkey bundle.
func VerifyEd25519File(filePath, sigPath, pubKeyPEMPath string) (bool, error) {
	pubKeys, err := ParseEd25519PEMPubKeyFile(pubKeyPEMPath)
	if err != nil {
		return false, err
	}
	sigRaw, err := os.ReadFile(sigPath)
	if err != nil {
		return false, err
	}
	f, err := os.Open(filePath)
	if err != nil {
		return false, err
	}
	defer f.Close()
	ok, _, err := VerifyEd25519Stream(f, sigRaw, pubKeys)
	return ok, err
}
