package voice

// Techniques as teachers name them, translated into what the anatomy does. Each one adjusts a gesture, so they
// stack: twang + mix + fry distortion is roughly Chester Bennington's melodic grit.
//
// From Mitchell Jay's "How to Sing Like Chester Bennington" (2025), with corrections where the usual words
// describe a sensation rather than a mechanism:
//  - "Mouth nasality", "m-yummy", "mask", "twang": nothing to do with the nose. The tube just above the folds
//    (epilarynx) narrows, usually with a higher larynx and a slightly squeezed throat; that tube then rings at
//    2-4 kHz, which the ear hears as bright, forward and cutting. The buzz felt in the face is sensation, not
//    where the sound goes. "Nose nasality" is the other thing: the soft palate opens.
//  - "Yawn sound": the larynx drops and the throat widens, which lowers the formants (dark, hooty).
//  - "Smile / angry dog": spread lips and raised cheeks shorten and widen the front of the tube, raising the
//    formants, especially F2 and F3. It doesn't remove low frequencies: the pitch and its harmonics stay; the
//    energy shifts up.
//  - "Neck tension / compression / constriction": the false folds and throat walls drawing in, and the larynx
//    riding up, on top of harder fold closure.
//  - "Support", "the jellies": breath pressure held steady by the abdominal and rib muscles. Quiet but supported
//    singing is steady, controlled pressure with lighter fold closure.
//  - "Mix": the thick (TA) and thin (CT) fold settings balanced, here ta around 0.5.
//  - "Fry distortion": with slack false folds drawn in close, the flow sets them buzzing at half the true folds'
//    rate (period doubling), which is the grit; the true folds keep the melody.
//  - Growl (not in that video): the aryepiglottic folds, the rim at the top of the larynx tube, flapping at a
//    low rate; the deeper, rattling distortion of metal screams.

Technique :: enum {Yawn, Twang, Nasal, Angry_Dog, Smile, Constricted, Fry_Distortion, Heavy_Distortion, Growl}

TECHNIQUE_NAMES := [Technique]string {
	.Yawn = "yawn (dark)", .Twang = "twang (\"mouth nasality\")", .Nasal = "nose nasality", .Angry_Dog = "angry dog (teeth)",
	.Smile = "smile", .Constricted = "constricted", .Fry_Distortion = "fry distortion", .Heavy_Distortion = "heavy distortion", .Growl = "growl",
}

apply :: proc(g: ^Gesture, t: Technique) {
	switch t {
	case .Yawn:
		g.larynx = -0.9
		g.tongue_root = 0.7
		g.velum = 0
		g.twang = 0
		g.jaw = min(g.jaw + 0.2, 1)
		g.lip_round = min(g.lip_round + 0.2, 1)
	case .Twang:
		g.twang = 0.85
		g.larynx = max(g.larynx, 0.5)
		g.pharynx_squeeze = max(g.pharynx_squeeze, 0.3)
		g.velum = 0
	case .Nasal:
		g.velum = 0.6
	case .Angry_Dog:
		g.lip_spread = 0.9
		g.lip_open = min(g.lip_open + 0.2, 1)
		g.cheeks = 0.8
		g.twang = max(g.twang, 0.4)
	case .Smile:
		g.lip_spread = 0.7
		g.cheeks = 0.6
	case .Constricted:
		g.false_folds = max(g.false_folds, 0.6)
		g.pharynx_squeeze = max(g.pharynx_squeeze, 0.5)
		g.larynx = max(g.larynx, 0.6)
		g.adduction = min(g.adduction + 0.15, 1)
	case .Fry_Distortion:
		g.false_folds, g.false_tension = 0.86, 0
		g.jitter = max(g.jitter, 0.6) // the grit between the buzzes
		g.lung_pressure = max(g.lung_pressure, 2)
	case .Heavy_Distortion:
		g.false_folds, g.false_tension = 0.92, 0
		g.jitter = max(g.jitter, 0.9)
		g.lung_pressure = max(g.lung_pressure, 2.5)
	case .Growl:
		// The aryepiglottic folds flapping above the larynx, with plenty of breath.
		g.growl, g.growl_tension = 0.93, 0.2
		g.lung_pressure = max(g.lung_pressure, 2.5)
		g.twang = max(g.twang, 0.3)
	}
}

with :: proc(g: Gesture, ts: ..Technique) -> Gesture {
	o := g
	for t in ts do apply(&o, t)
	return o
}
