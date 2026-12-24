// Lets a reader go through the loop one step at a time. It starts with every step showing, because
// the two laps only make sense side by side.
const controls = document.querySelector(".controls");

if (controls) {
  const steps = [...document.querySelectorAll(".step")];
  const laps = [...document.querySelectorAll(".lap")];
  const button = (name) => controls.querySelector(`[data-step="${name}"]`);
  const status = controls.querySelector('[role="status"]');
  let current = -1; // -1 shows every step

  const show = (next) => {
    current = next;
    steps.forEach((step, i) => { step.hidden = current >= 0 && i !== current; });
    laps.forEach((lap) => { lap.hidden = !lap.querySelector(".step:not([hidden])"); });
    // aria-disabled keeps focus on the button, where disabled would drop it.
    button("previous").setAttribute("aria-disabled", current <= 0);
    button("next").setAttribute("aria-disabled", current === steps.length - 1);
    status.textContent = current < 0 ? `All ${steps.length} steps` : `Step ${current + 1} of ${steps.length}`;
  };

  button("previous").addEventListener("click", () => { if (current > 0) show(current - 1); });
  button("next").addEventListener("click", () => { if (current < steps.length - 1) show(current + 1); });
  button("all").addEventListener("click", () => show(-1));

  show(current);
  controls.hidden = false;
}
