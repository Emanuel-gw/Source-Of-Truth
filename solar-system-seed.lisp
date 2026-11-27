(in-package #:source-of-truth)
;;;; solar-system-seed.lisp
;;;; Wikipedia-sourced seed data for Source-Of-Truth

;; ------------------------------------------------------------------
;; 1. RELATIONS, RULES & CONSTRAINTS
;; ------------------------------------------------------------------

;; Taxonomy: separate class hierarchy (subclass-of) from concrete instances (is-a)
(register :relation 'subclass-of :transitive t)
(register :rule 'instance-inheritance
          "if ?x is-a ?class and ?class subclass-of ?parent then ?x is-a ?parent"
          :doc "Concrete individuals inherit all parent categories of their class.")

;; Unique relations (one primary body per orbiting object)
(register :relation 'orbits :unique t)

;; Domain rules
(register :rule 'planets-orbit-sun
          "if ?x is-a planet then ?x orbits sun")

(register :rule 'giants-have-rings
          "if ?x is-a giant-planet then ?x has ring-system")

;; Default rule + non-monotonic exceptions (JTMS test)
(register :rule 'planets-rotate-prograde
          "if ?x is-a planet then ?x rotation prograde")

(except "if ?x rotation retrograde" :from 'planets-rotate-prograde)

;; Contradiction constraints
(forbid "(?x is-a planet) and (?x is-a dwarf-planet)")
(forbid "(?x rotation prograde) and (?x rotation retrograde)")

;; ------------------------------------------------------------------
;; 2. TAXONOMY (Wikipedia: Solar System / Planet / Dwarf planet)
;; ------------------------------------------------------------------

(tell '(terrestrial-planet subclass-of planet) :source :wikipedia)
(tell '(giant-planet subclass-of planet)       :source :wikipedia)
(tell '(gas-giant subclass-of giant-planet)    :source :wikipedia)
(tell '(ice-giant subclass-of giant-planet)    :source :wikipedia)
(tell '(planet subclass-of celestial-body)     :source :wikipedia)
(tell '(dwarf-planet subclass-of celestial-body) :source :wikipedia)
(tell '(moon subclass-of celestial-body)       :source :wikipedia)

;; ------------------------------------------------------------------
;; 3. PLANETS & REGIONS
;; ------------------------------------------------------------------

;; Inner / Terrestrial planets
(tell '(mercury is-a terrestrial-planet) :source :wikipedia)
(tell '(venus   is-a terrestrial-planet) :source :wikipedia)
(tell '(earth   is-a terrestrial-planet) :source :wikipedia)
(tell '(mars    is-a terrestrial-planet) :source :wikipedia)

(tell '(mercury located-in inner-solar-system) :source :wikipedia)
(tell '(venus   located-in inner-solar-system) :source :wikipedia)
(tell '(earth   located-in inner-solar-system) :source :wikipedia)
(tell '(mars    located-in inner-solar-system) :source :wikipedia)

;; Outer / Giant planets
(tell '(jupiter is-a gas-giant) :source :wikipedia)
(tell '(saturn  is-a gas-giant) :source :wikipedia)
(tell '(uranus  is-a ice-giant) :source :wikipedia)
(tell '(neptune is-a ice-giant) :source :wikipedia)

(tell '(jupiter located-in outer-solar-system) :source :wikipedia)
(tell '(saturn  located-in outer-solar-system) :source :wikipedia)
(tell '(uranus  located-in outer-solar-system) :source :wikipedia)
(tell '(neptune located-in outer-solar-system) :source :wikipedia)

;; Retrograde rotation exceptions (should invalidate default prograde)
(tell '(venus  rotation retrograde) :source :wikipedia)
(tell '(uranus rotation retrograde) :source :wikipedia)

;; ------------------------------------------------------------------
;; 4. DWARF PLANETS
;; ------------------------------------------------------------------

(tell '(ceres    is-a dwarf-planet) :source :wikipedia)
(tell '(pluto    is-a dwarf-planet) :source :wikipedia)
(tell '(haumea   is-a dwarf-planet) :source :wikipedia)
(tell '(makemake is-a dwarf-planet) :source :wikipedia)
(tell '(eris     is-a dwarf-planet) :source :wikipedia)

(tell '(ceres    located-in asteroid-belt)  :source :wikipedia)
(tell '(pluto    located-in kuiper-belt)    :source :wikipedia)
(tell '(haumea   located-in kuiper-belt)    :source :wikipedia)
(tell '(makemake located-in kuiper-belt)    :source :wikipedia)
(tell '(eris     located-in scattered-disc) :source :wikipedia)

;; ------------------------------------------------------------------
;; 5. MAJOR MOONS
;; ------------------------------------------------------------------

(tell '(luna      is-a moon) :source :wikipedia)
(tell '(luna      orbits earth) :source :wikipedia)

(tell '(io        is-a moon) :source :wikipedia)
(tell '(europa    is-a moon) :source :wikipedia)
(tell '(ganymede  is-a moon) :source :wikipedia)
(tell '(callisto  is-a moon) :source :wikipedia)
(tell '(io        orbits jupiter) :source :wikipedia)
(tell '(europa    orbits jupiter) :source :wikipedia)
(tell '(ganymede  orbits jupiter) :source :wikipedia)
(tell '(callisto  orbits jupiter) :source :wikipedia)

(tell '(titan     is-a moon) :source :wikipedia)
(tell '(enceladus is-a moon) :source :wikipedia)
(tell '(titan     orbits saturn) :source :wikipedia)
(tell '(enceladus orbits saturn) :source :wikipedia)

(tell '(titania   is-a moon) :source :wikipedia)
(tell '(titania   orbits uranus) :source :wikipedia)

(tell '(triton    is-a moon) :source :wikipedia)
(tell '(triton    orbits neptune) :source :wikipedia)

(tell '(charon    is-a moon) :source :wikipedia)
(tell '(charon    orbits pluto) :source :wikipedia)
