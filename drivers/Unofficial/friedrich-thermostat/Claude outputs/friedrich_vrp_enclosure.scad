// Friedrich VRP – ESP32 RS485 enclosure (surface mount on drywall)
// Box screws to the wall; the thermostat screws to the front plate.
// One Cat6 enters low on the left side; the thermostat lead exits through the front plate.
//
// All sizes in mm. Values marked ESTIMATE come from a photo – check them before printing.
//
// Render one part at a time:  part = "box" | "plate" | "template" | "assembly"
// "template" = 1 mm test sheet with the thermostat holes + wire opening, to check fit before the full print.

part = "assembly";

/* ---------- Thermostat: Friedrich VRPXEMRT2 (139.7 x 102 mm per spec) ---------- */
// Hole spacing measured with a tape by Felix (photo reading gave ~101 x 31 – print part="template" to confirm).
th_w = 139.7;          // thermostat outer width (reference only)
th_h = 102;            // thermostat outer height (reference only)
th_hole_dx = 105;      // horizontal centre-to-centre of the 4 back-plate holes
th_hole_dy = 32.5;     // vertical centre-to-centre
th_holes = [[-th_hole_dx/2, -th_hole_dy/2], [th_hole_dx/2, -th_hole_dy/2],
            [-th_hole_dx/2,  th_hole_dy/2], [th_hole_dx/2,  th_hole_dy/2]];
th_screw_pilot = 2.8;  // pilot for #6 self-tapping screws
wire_hole = [30, 25];  // pass-through, larger than the ~24 x 20 mm opening in the thermostat back
wire_hole_pos = [0, -9.5]; // opening centre relative to the centre of the 4 holes

/* ---------- Box ---------- */
box_w = th_w;          // outer width  – same as the thermostat
box_h = th_h;          // outer height – same as the thermostat
box_d = 32;            // outer depth from wall to front of box (plate adds plate_t)
wall  = 2.4;
floor_t = 2.4;         // back wall (against drywall)
corner_r = 22;         // large radius to follow the thermostat's rounded shape

/* ---------- Front plate ---------- */
plate_t = 3;
lip_d = 2.5;           // locating lip that drops into the box opening
fit = 0.3;             // clearance between lip and box walls

/* ---------- Lid screws (box corners) ---------- */
boss_d = 7.5;
boss_hole = 2.5;       // M3 self-tap pilot; use 4.0 for M3 heat-set inserts
boss_inset = corner_r - (corner_r - wall - boss_d/2 + 0.5) / sqrt(2); // tuck bosses into the rounded corners
lid_screw_clear = 3.4;
lid_screw_head = 6.2;

/* ---------- Wall mounting ---------- */
mount_holes = [[-40, 10], [40, 10]];  // relative to box centre
mount_hole_d = 4.5;    // #8 screw / drywall anchor
mount_head_d = 9;

/* ---------- Cat6 entry (left side, low, open to the wall) ---------- */
cat6_d = 7.5;          // Cat6 jacket ~6.2 mm + clearance
cat6_y = 30;           // height of cable centre above box bottom (outer)
cat6_z = floor_t + cat6_d/2 + 0.5; // distance of cable centre from wall

/* ---------- Strain relief (zip-tie anchor near the Cat6 entry) ---------- */
tie_pos = [14, 30];     // x, y of anchor centre
tie_slot = [4, 2];      // zip-tie slot size

/* ---------- Vents (top + bottom walls) ---------- */
vent_n = 8;
vent_w = 2;
vent_len_frac = 0.55;   // fraction of box depth

$fn = 48;

/* ================= helpers ================= */
module rrect(w, h, r, t) {
  linear_extrude(t) offset(r) offset(-r) square([w, h]);
}

boss_pts = [[boss_inset, boss_inset], [box_w - boss_inset, boss_inset],
            [boss_inset, box_h - boss_inset], [box_w - boss_inset, box_h - boss_inset]];

/* ================= box ================= */
module box() {
  difference() {
    union() {
      difference() {
        rrect(box_w, box_h, corner_r, box_d);
        translate([wall, wall, floor_t]) rrect(box_w - 2*wall, box_h - 2*wall, max(corner_r - wall, 0.5), box_d);
      }
      // corner bosses for lid screws
      for (p = boss_pts) translate([p[0], p[1], 0]) cylinder(d = boss_d, h = box_d);
      // zip-tie anchor
      translate([tie_pos[0] - 4, tie_pos[1] - 5, floor_t]) cube([8, 10, 6]);
    }
    // lid screw pilots
    for (p = boss_pts) translate([p[0], p[1], box_d - 14]) cylinder(d = boss_hole, h = 15);
    // zip-tie slot through the anchor
    translate([tie_pos[0] - 6, tie_pos[1] - tie_slot[0]/2, floor_t + 2]) cube([12, tie_slot[0], tie_slot[1]]);
    // wall mounting holes (countersunk from inside)
    for (m = mount_holes) translate([box_w/2 + m[0], box_h/2 + m[1], -1]) {
      cylinder(d = mount_hole_d, h = floor_t + 2);
      translate([0, 0, floor_t - 1.2]) cylinder(d1 = mount_hole_d, d2 = mount_head_d, h = 2.3);
    }
    // Cat6 entry: U-notch in left wall, open to the wall side so the box can sit over the cable
    translate([-1, cat6_y, 0]) rotate([0, 90, 0]) {
      translate([-cat6_z, 0, 0]) cylinder(d = cat6_d, h = wall + 2);
      translate([-cat6_z, -cat6_d/2, 0]) cube([cat6_z + 1, cat6_d, wall + 2]);
    }
    // vents on top and bottom walls
    vent_len = box_d * vent_len_frac;
    span = box_w - 2*corner_r - 6;   // keep vents on the straight part of the wall
    for (i = [0 : vent_n - 1]) {
      x = corner_r + 3 + i * span / (vent_n - 1) - vent_w/2;
      for (y = [-1, box_h - wall - 1])
        translate([x, y, (box_d - vent_len)/2 + 2]) cube([vent_w, wall + 2, vent_len]);
    }
  }
}

/* ================= front plate ================= */
module plate() {
  difference() {
    union() {
      rrect(box_w, box_h, corner_r, plate_t);
      // locating lip (sits inside the box opening), notched around bosses
      difference() {
        translate([wall + fit, wall + fit, -lip_d])
          rrect(box_w - 2*(wall + fit), box_h - 2*(wall + fit), max(corner_r - wall, 0.5), lip_d);
        translate([wall + fit + 1.6, wall + fit + 1.6, -lip_d - 1])
          rrect(box_w - 2*(wall + fit + 1.6), box_h - 2*(wall + fit + 1.6), 0.5, lip_d + 2);
        for (p = boss_pts) translate([p[0], p[1], -lip_d - 1]) cylinder(d = boss_d + 1, h = lip_d + 1);
      }
      // thicker bosses behind the thermostat screw holes
      for (h = th_holes) translate([box_w/2 + h[0], box_h/2 + h[1], -6]) cylinder(d = 8, h = 6);
    }
    // lid screws, countersunk on the front
    for (p = boss_pts) translate([p[0], p[1], -lip_d - 1]) {
      cylinder(d = lid_screw_clear, h = plate_t + lip_d + 2);
      translate([0, 0, lip_d + 1 + plate_t - 1.8]) cylinder(d1 = lid_screw_clear, d2 = lid_screw_head, h = 1.81);
    }
    // thermostat screw pilots
    for (h = th_holes) translate([box_w/2 + h[0], box_h/2 + h[1], -7]) cylinder(d = th_screw_pilot, h = plate_t + 8);
    // thermostat lead pass-through
    translate([box_w/2 + wire_hole_pos[0], box_h/2 + wire_hole_pos[1], -8])
      linear_extrude(plate_t + 10) offset(2) offset(-2) square(wire_hole, center = true);
  }
}

/* ================= output ================= */
if (part == "box") box();
else if (part == "plate") translate([0, 0, plate_t]) rotate([180, 0, 0]) translate([0, -box_h, 0]) plate(); // print face-down
else if (part == "template") difference() {
  rrect(box_w, box_h, corner_r, 1);
  for (h = th_holes) translate([box_w/2 + h[0], box_h/2 + h[1], -1]) cylinder(d = th_screw_pilot, h = 3);
  translate([box_w/2 + wire_hole_pos[0], box_h/2 + wire_hole_pos[1], -1])
    linear_extrude(3) offset(2) offset(-2) square(wire_hole, center = true);
}
else {
  color("lightgray") box();
  color("steelblue", 0.85) translate([0, 0, box_d + 25]) plate();
  %translate([box_w/2, box_h/2, box_d + 25 + plate_t + 0.5]) scale([th_w, th_h, 1]) cylinder(d = 1, h = 23); // thermostat footprint (approx)
}
