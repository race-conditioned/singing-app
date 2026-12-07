// An articulatory voice: a body (anatomy, fixed for a person) and a gesture (what moves while singing).
// Lengths in the structs are in cm and areas in cm², so presets read like anatomy tables; the simulation converts.
package voice

Body :: struct {
	name:              string,
	// Larynx
	fold_length:       f64, // membranous vocal fold length at rest
	fold_thickness:    f64, // vertical contact depth at rest
	fold_depth:        f64, // how deep into the fold the vibration reaches
	fold_stiffness:    f64, // 1 = typical tissue
	false_fold_size:   f64, // 1 = typical; bigger false folds distort more readily
	ae_fold_size:      f64, // aryepiglottic folds, 1 = typical: bigger growl more readily
	// Tube just above the folds and the pouches beside it: ring and twang
	epilarynx_length:  f64,
	epilarynx_area:    f64,
	piriform_length:   f64,
	piriform_area:     f64, // both sides together
	// Throat
	pharynx_length:    f64, // top of the epilarynx to the level of the uvula
	pharynx_width:     f64, // side to side
	pharynx_depth:     f64, // front to back, tongue root to back wall
	tonsils:           f64, // 0 none .. 1 large: narrows the back of the mouth
	// Mouth
	oral_length:       f64, // uvula to teeth
	palate_height:     f64, // vault above the resting tongue
	palate_width:      f64,
	mouth_width:       f64, // lip corners
	lip_thickness:     f64, // length of the lip tube
	tongue_size:       f64, // 1 = fills the mouth as usual; more crowds the vowels
	// Nose
	nasal_length:      f64,
	nasal_area:        f64,
	sinus_volume:      f64, // cm³, maxillary sinuses
	adenoids:          f64, // 0 .. 1, narrows the nasopharynx
	// Below the folds
	trachea_length:    f64,
	trachea_area:      f64,
	lung_volume:       f64, // litres of usable air
	// Tissue
	wall_softness:     f64, // 1 = typical; softer walls damp the resonances
}

// The voice types. Tract and fold sizes follow published averages (e.g. Titze, Principles of Voice Production;
// Fitch & Giedd 1999; Roers et al. 2009 for fold length by voice type); the rest is typical anatomy.
TENOR :: Body {
	name = "Tenor (lyric)",
	fold_length = 1.5, fold_thickness = 0.30, fold_depth = 0.34, fold_stiffness = 1, false_fold_size = 1, ae_fold_size = 1,
	epilarynx_length = 2.7, epilarynx_area = 1.0, piriform_length = 1.8, piriform_area = 1.2,
	pharynx_length = 6.3, pharynx_width = 2.6, pharynx_depth = 1.6, tonsils = 0.2,
	oral_length = 7.0, palate_height = 1.0, palate_width = 3.2, mouth_width = 4.4, lip_thickness = 1.0,
	tongue_size = 1,
	nasal_length = 11, nasal_area = 2.0, sinus_volume = 15, adenoids = 0,
	trachea_length = 12, trachea_area = 2.4, lung_volume = 4.5,
	wall_softness = 1,
}

PRESETS := [?]Body {
	derive(TENOR, "Bass", tract = 1.09, folds = 1.14, width = 1.08, lungs = 1.15),
	derive(TENOR, "Bass-baritone", tract = 1.06, folds = 1.1, width = 1.06, lungs = 1.1),
	derive(TENOR, "Baritone", tract = 1.04, folds = 1.06, width = 1.04, lungs = 1.05),
	derive(TENOR, "Tenor (dramatic)", tract = 1.01, folds = 1.03, width = 1.03, lungs = 1.05),
	TENOR,
	derive(TENOR, "Tenor (light)", tract = 0.98, folds = 0.95, width = 0.97, lungs = 0.95),
	derive(TENOR, "Countertenor", tract = 1.0, folds = 0.97, width = 1.0, lungs = 1.0),
	derive(TENOR, "Contralto", tract = 0.9, folds = 0.73, width = 0.88, lungs = 0.8, female = true),
	derive(TENOR, "Mezzo-soprano", tract = 0.88, folds = 0.69, width = 0.86, lungs = 0.78, female = true),
	derive(TENOR, "Soprano (dramatic)", tract = 0.87, folds = 0.67, width = 0.86, lungs = 0.78, female = true),
	derive(TENOR, "Soprano (lyric)", tract = 0.85, folds = 0.64, width = 0.84, lungs = 0.75, female = true),
	derive(TENOR, "Soprano (light)", tract = 0.83, folds = 0.6, width = 0.82, lungs = 0.72, female = true),
}

// derive scales a body. Women's throats are shorter in proportion to their mouths than men's, which is part of
// why their timbre differs beyond pitch.
derive :: proc "contextless" (b: Body, name: string, tract, folds, width, lungs: f64, female := false) -> Body {
	o := b
	o.name = name
	ph := tract * (female ? 0.86 : 1)
	o.pharynx_length *= ph
	o.epilarynx_length *= tract
	o.piriform_length *= tract
	o.oral_length *= tract * (female ? 1.04 : 1)
	o.nasal_length *= tract
	o.lip_thickness *= tract
	o.trachea_length *= tract
	o.fold_length *= folds
	o.fold_thickness *= female ? 0.8 : folds
	o.fold_depth *= female ? 0.85 : folds
	for p in ([]^f64{&o.pharynx_width, &o.pharynx_depth, &o.palate_width, &o.mouth_width}) do p^ *= width
	for p in ([]^f64{&o.epilarynx_area, &o.piriform_area, &o.nasal_area, &o.trachea_area}) do p^ *= width * width
	o.palate_height *= width
	o.sinus_volume *= width * width * width
	o.lung_volume *= lungs
	return o
}

// build adjusts a body for height (cm) and weight (kg), from a person of 178 cm and 75 kg. Height scales the
// tube a little; weight adds soft tissue in the neck: a narrower, softer-walled throat and a bigger tongue.
// Each dial stays adjustable afterwards.
build :: proc "contextless" (b: Body, height, weight: f64) -> Body {
	o := b
	s := height / 178
	t := 0.35 * (s - 1) + 1 // tract length follows height only loosely
	o.pharynx_length *= t
	o.oral_length *= t
	o.trachea_length *= s
	o.lung_volume *= s * s * s
	bmi := weight / (height * height / 10000)
	fat := clamp((bmi - 23) / 12, -0.5, 1)
	o.pharynx_depth *= 1 - 0.12 * fat
	o.wall_softness *= 1 + 0.4 * fat
	o.tongue_size *= 1 + 0.08 * fat
	return o
}

// scale_tract: the same body with a tract k times as long (throat, mouth, lips, nose, and the tube above the folds).
scale_tract :: proc(b: Body, k: f64) -> Body {
	o := b
	for p in ([]^f64{&o.pharynx_length, &o.oral_length, &o.epilarynx_length, &o.lip_thickness, &o.nasal_length, &o.piriform_length}) do p^ *= k
	return o
}
