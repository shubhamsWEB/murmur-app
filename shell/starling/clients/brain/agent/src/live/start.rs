//! Port of the agent half of `Session.live_start` in src/starling/server/session.py (Starling @ e369e3e, MIT,
//! Copyright (c) 2026 Starling contributors).
//!
//! `server::session` takes how Live starts from its `SessionEnv.live` factory; [`session_factory`] is the one the
//! Python builds inline: `make_backend(spec, cfg, silence_ms=cfg.live_silence_ms)`, a grounder when `cfg.grounder` is
//! set (none when it cannot be made), the client's AX query when it declared `ax.query`, the decider, the element
//! tables of a remote session bound to a target app, `Resolver`, `LiveAgent(session, backend, resolver, decider,
//! speak)` and `agent.start()`. When start fails the backend is closed (its own failure ignored) and the original
//! error is what the session reports.

use std::sync::Arc;

use super::agent::{LiveAgent, LiveAgentOptions, LiveHost};
use super::base::{LiveBackend, PyErr};
use super::resolve::{AxQuery, Grounder, ProviderGrounder, Resolver, TargetFinder};
use super::{MakeOptions, make_backend};
use crate::config::Config;
use crate::server::session::{LiveAgentSession, LiveFactory, LiveSession, PyError, Session};

/// Makes the backend for a spec (`make_backend`); tests stand another in.
pub type BackendMaker = Arc<dyn Fn(&str, &Config) -> Result<Arc<dyn LiveBackend>, PyErr> + Send + Sync>;

/// `make_backend(spec, cfg, silence_ms=cfg.live_silence_ms)`
pub fn default_backend_maker() -> BackendMaker {
    Arc::new(|spec, cfg| {
        make_backend(
            Some(spec),
            cfg,
            MakeOptions {
                silence_ms: Some(cfg.live_silence_ms),
            },
        )
    })
}

/// Told of each agent the factory starts (tests read the Python's `s.live` through it).
pub type OnStart = Arc<dyn Fn(&Arc<LiveAgent>) + Send + Sync>;

/// The Python's `live_start` agent, for `SessionEnv.live`.
pub fn session_factory(make: BackendMaker) -> LiveFactory {
    session_factory_observed(make, Arc::new(|_| {}))
}

/// [`session_factory`], telling `on_start` of each agent it starts.
pub fn session_factory_observed(make: BackendMaker, on_start: OnStart) -> LiveFactory {
    Arc::new(move |session: Session, spec: String, speak: bool| {
        let (make, on_start) = (make.clone(), on_start.clone());
        Box::pin(async move {
            let cfg = session.cfg().clone();
            let backend = make(&spec, &cfg).map_err(PyError::from)?;
            match start(&session, &cfg, backend.clone(), speak).await {
                Ok(agent) => {
                    on_start(&agent);
                    Ok(Arc::new(LiveAgentSession(agent)) as Arc<dyn LiveSession>)
                }
                Err(e) => {
                    let _ = backend.close().await; // keep the original startup error
                    Err(e)
                }
            }
        })
    })
}

async fn start(
    session: &Session,
    cfg: &Config,
    backend: Arc<dyn LiveBackend>,
    speak: bool,
) -> Result<Arc<LiveAgent>, PyError> {
    let grounder: Option<Arc<dyn Grounder>> = if cfg.grounder.is_empty() {
        None
    } else {
        ProviderGrounder::new(&cfg.grounder, cfg)
            .ok()
            .map(|g| Arc::new(g) as Arc<dyn Grounder>)
    };
    let (has_ax, bound) = session.with_state(|st| (st.capabilities.contains("ax.query"), st.target_app.is_some()));
    let ax: Option<AxQuery> = has_ax.then(|| {
        let s = session.clone();
        Arc::new(move || {
            let s = s.clone();
            Box::pin(async move { s.ax_query().await }) as super::base::BoxFut<'static, _>
        }) as AxQuery
    });
    let decider =
        crate::decide::get_decider(&cfg.decider, Some(cfg)).map_err(|e| PyError::new(e.type_name(), e.to_string()))?;
    let elements = (bound && !session.local()).then(|| session.elements());
    let ring = session.ring();
    let resolver = Resolver::new(
        ax,
        grounder,
        Arc::new(move || ring.newest()),
        Some(decider.clone()),
        elements,
    );
    let agent = LiveAgent::new(
        Arc::new(session.clone()) as Arc<dyn LiveHost>,
        backend,
        Some(Arc::new(resolver) as Arc<dyn TargetFinder>),
        Some(decider),
        LiveAgentOptions {
            speak,
            ..LiveAgentOptions::default()
        },
    );
    agent.start().await.map_err(PyError::from)?;
    Ok(agent)
}
