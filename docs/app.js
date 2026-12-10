/**
 * Migration Validator Version 5 — Static Showcase Interactions
 * Permitted interactions only:
 * - Smooth anchored navigation & active nav indication
 * - Progressive scroll reveals (reduced-motion aware)
 * - Simple visual layer transitions
 * - Accessible mobile navigation drawer
 * - Back-to-top control
 * Pure client-side presentation interactions only.
 */

export const LAYER_TITLES = [
  'Applications and Runtimes',
  'Windows Services and Identities',
  'Folders and Environment',
  'wrapper.conf',
  'Connectivity and Middleware',
  'Operational Health',
];

/**
 * Computes which navigation section id should be active given scroll offset
 * and an ordered list of section measurements ({ id, top }).
 * @param {Array<{ id: string, top: number }>} sections
 * @param {number} scrollY
 * @param {number} offset
 * @returns {string}
 */
export function computeActiveSectionId(sections, scrollY, offset = 140) {
  if (!Array.isArray(sections) || sections.length === 0) {
    return 'overview';
  }
  const probeY = scrollY + offset;
  let activeId = sections[0].id;
  for (let i = 0; i < sections.length; i += 1) {
    if (sections[i].top <= probeY) {
      activeId = sections[i].id;
    } else {
      break;
    }
  }
  return activeId;
}

/**
 * Computes normalized vertical reading progress in [0, 1].
 * @param {number} scrollY
 * @param {number} scrollHeight
 * @param {number} viewportHeight
 * @returns {number}
 */
export function computeReadingProgress(scrollY, scrollHeight, viewportHeight) {
  const maxScroll = scrollHeight - viewportHeight;
  if (maxScroll <= 0) {
    return 0;
  }
  const ratio = scrollY / maxScroll;
  return Math.max(0, Math.min(1, ratio));
}

/**
 * Clamps a 1-based layer number into [1, totalLayers].
 * @param {number} layerNum
 * @param {number} totalLayers
 * @returns {number}
 */
export function clampLayerIndex(layerNum, totalLayers = 6) {
  const parsed = Number.isFinite(layerNum) ? Math.trunc(layerNum) : 1;
  return Math.max(1, Math.min(totalLayers, parsed));
}

/**
 * Computes the horizontal SVG translateX offset for the 6-layer depth indicator.
 * @param {number} layerNum
 * @returns {number}
 */
export function getDepthIndicatorOffset(layerNum) {
  const clamped = clampLayerIndex(layerNum, 6);
  return (clamped - 1) * 50;
}

/**
 * Determines whether the floating back-to-top button should be visible.
 * @param {number} scrollY
 * @param {number} threshold
 * @returns {boolean}
 */
export function shouldShowBackToTop(scrollY, threshold = 520) {
  return scrollY >= threshold;
}

function initShowcase() {
  const prefersReducedMotion =
    typeof window.matchMedia === 'function' &&
    window.matchMedia('(prefers-reduced-motion: reduce)').matches;

  const progressBar = document.getElementById('reading-progress-bar');
  const backToTopBtn = document.getElementById('back-to-top');
  const backToTopFooterBtn = document.getElementById('back-to-top-footer');
  const navLinks = Array.from(document.querySelectorAll('[data-nav-link]'));
  const drawerLinks = Array.from(document.querySelectorAll('[data-drawer-link]'));
  const trackedSections = Array.from(document.querySelectorAll('main > section[data-section]'));

  /* 1. Progressive Scroll Reveals */
  const revealNodes = Array.from(document.querySelectorAll('.reveal'));
  if (!prefersReducedMotion && 'IntersectionObserver' in window && revealNodes.length > 0) {
    document.documentElement.classList.add('js-reveal-ready');
    const revealObserver = new IntersectionObserver(
      (entries) => {
        entries.forEach((entry) => {
          if (entry.isIntersecting) {
            entry.target.classList.add('is-visible');
            revealObserver.unobserve(entry.target);
          }
        });
      },
      { rootMargin: '0px 0px -8% 0px', threshold: 0.08 }
    );

    revealNodes.forEach((el) => {
      const rect = el.getBoundingClientRect();
      if (rect.top < window.innerHeight * 0.95) {
        el.classList.add('is-visible');
      } else {
        revealObserver.observe(el);
      }
    });
  } else {
    revealNodes.forEach((el) => el.classList.add('is-visible'));
  }

  /* 2. Active Navigation & Reading Progress & Back-to-Top */
  const setActiveNav = (sectionId) => {
    navLinks.forEach((link) => {
      const isActive = link.getAttribute('data-nav-link') === sectionId;
      link.classList.toggle('is-active', isActive);
      if (isActive) {
        link.setAttribute('aria-current', 'location');
      } else {
        link.removeAttribute('aria-current');
      }
    });

    drawerLinks.forEach((link) => {
      const href = link.getAttribute('href') || '';
      const isActive = href === `#${sectionId}`;
      link.classList.toggle('is-active', isActive);
    });
  };

  let scrollTicking = false;
  const updateScrollState = () => {
    scrollTicking = false;
    const scrollY = window.scrollY || window.pageYOffset || 0;

    if (progressBar) {
      const progress = computeReadingProgress(
        scrollY,
        document.documentElement.scrollHeight,
        window.innerHeight
      );
      progressBar.style.transform = `scaleX(${progress.toFixed(4)})`;
    }

    if (backToTopBtn) {
      backToTopBtn.hidden = !shouldShowBackToTop(scrollY);
    }

    if (trackedSections.length > 0) {
      const measurements = trackedSections.map((section) => ({
        id: section.getAttribute('data-section') || 'overview',
        top: section.getBoundingClientRect().top + scrollY,
      }));
      const activeId = computeActiveSectionId(measurements, scrollY, 180);
      setActiveNav(activeId);
    }
  };

  const onScroll = () => {
    if (!scrollTicking) {
      scrollTicking = true;
      window.requestAnimationFrame(updateScrollState);
    }
  };

  window.addEventListener('scroll', onScroll, { passive: true });
  window.addEventListener('resize', onScroll, { passive: true });
  updateScrollState();

  /* 3. Back-to-Top Controls */
  const scrollToTop = () => {
    window.scrollTo({
      top: 0,
      behavior: prefersReducedMotion ? 'auto' : 'smooth',
    });
  };

  if (backToTopBtn) {
    backToTopBtn.addEventListener('click', scrollToTop);
  }
  if (backToTopFooterBtn) {
    backToTopFooterBtn.addEventListener('click', scrollToTop);
  }

  /* 4. Validation Layers Visual Transitions (Scroll + Interactive Selection) */
  const layerButtons = Array.from(document.querySelectorAll('[data-layer-btn]'));
  const layerPanels = Array.from(document.querySelectorAll('[data-layer-panel]'));
  const depthIndicator = document.getElementById('depth-bar-indicator');
  const depthCaption = document.getElementById('layer-depth-caption');

  let activeLayer = 1;
  const setActiveLayer = (layerNum) => {
    const nextLayer = clampLayerIndex(layerNum, LAYER_TITLES.length);
    activeLayer = nextLayer;

    layerButtons.forEach((btn) => {
      const btnNum = Number(btn.getAttribute('data-layer-btn'));
      const isSelected = btnNum === nextLayer;
      btn.classList.toggle('is-active', isSelected);
      btn.setAttribute('aria-selected', isSelected ? 'true' : 'false');
    });

    layerPanels.forEach((panel) => {
      const panelNum = Number(panel.getAttribute('data-layer-panel'));
      panel.classList.toggle('is-active', panelNum === nextLayer);
    });

    if (depthIndicator) {
      const offsetX = getDepthIndicatorOffset(nextLayer);
      depthIndicator.style.transform = `translateX(${offsetX}px)`;
    }

    if (depthCaption) {
      const padded = String(nextLayer).padStart(2, '0');
      depthCaption.textContent = `Layer ${padded} of 06 · ${LAYER_TITLES[nextLayer - 1]}`;
    }
  };

  layerButtons.forEach((btn) => {
    btn.addEventListener('click', () => {
      const num = Number(btn.getAttribute('data-layer-btn'));
      setActiveLayer(num);
      const targetPanel = document.getElementById(`layer-panel-${num}`);
      if (targetPanel) {
        targetPanel.scrollIntoView({
          behavior: prefersReducedMotion ? 'auto' : 'smooth',
          block: 'center',
        });
      }
    });

    btn.addEventListener('keydown', (event) => {
      if (event.key === 'ArrowDown' || event.key === 'ArrowRight') {
        event.preventDefault();
        const next = clampLayerIndex(activeLayer + 1, LAYER_TITLES.length);
        setActiveLayer(next);
        const nextBtn = layerButtons[next - 1];
        if (nextBtn instanceof HTMLElement) {
          nextBtn.focus();
        }
      } else if (event.key === 'ArrowUp' || event.key === 'ArrowLeft') {
        event.preventDefault();
        const prev = clampLayerIndex(activeLayer - 1, LAYER_TITLES.length);
        setActiveLayer(prev);
        const prevBtn = layerButtons[prev - 1];
        if (prevBtn instanceof HTMLElement) {
          prevBtn.focus();
        }
      }
    });
  });

  if ('IntersectionObserver' in window && layerPanels.length > 0) {
    const layerObserver = new IntersectionObserver(
      (entries) => {
        entries.forEach((entry) => {
          if (entry.isIntersecting) {
            const num = Number(entry.target.getAttribute('data-layer-panel'));
            if (num) {
              setActiveLayer(num);
            }
          }
        });
      },
      { rootMargin: '-32% 0px -48% 0px', threshold: 0.1 }
    );

    layerPanels.forEach((panel) => layerObserver.observe(panel));
  }

  /* 5. Accessible Mobile Navigation Drawer */
  const menuToggle = document.getElementById('mobile-menu-toggle');
  const drawer = document.getElementById('mobile-drawer');
  const drawerCloseBtn = document.getElementById('mobile-drawer-close');
  const drawerBackdrop = document.querySelector('[data-drawer-close]');

  const openDrawer = () => {
    if (!drawer || !menuToggle) return;
    drawer.hidden = false;
    menuToggle.setAttribute('aria-expanded', 'true');
    document.body.style.overflow = 'hidden';
    if (drawerCloseBtn instanceof HTMLElement) {
      drawerCloseBtn.focus();
    }
  };

  const closeDrawer = (restoreFocus = true) => {
    if (!drawer || !menuToggle || drawer.hidden) return;
    drawer.hidden = true;
    menuToggle.setAttribute('aria-expanded', 'false');
    document.body.style.overflow = '';
    if (restoreFocus && menuToggle instanceof HTMLElement) {
      menuToggle.focus();
    }
  };

  if (menuToggle) {
    menuToggle.addEventListener('click', openDrawer);
  }
  if (drawerCloseBtn) {
    drawerCloseBtn.addEventListener('click', () => closeDrawer(true));
  }
  if (drawerBackdrop) {
    drawerBackdrop.addEventListener('click', () => closeDrawer(true));
  }

  drawerLinks.forEach((link) => {
    link.addEventListener('click', () => closeDrawer(false));
  });

  document.addEventListener('keydown', (event) => {
    if (event.key === 'Escape' && drawer && !drawer.hidden) {
      closeDrawer(true);
    }
  });
}

if (typeof window !== 'undefined' && typeof document !== 'undefined') {
  if (document.readyState === 'loading') {
    document.addEventListener('DOMContentLoaded', initShowcase);
  } else {
    initShowcase();
  }
}
