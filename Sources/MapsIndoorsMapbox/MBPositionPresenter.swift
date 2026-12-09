import Foundation
@preconcurrency import MapboxMaps
@_spi(Private) import MapsIndoorsCore

/// Owns the blue-dot layers on a Mapbox map. Main-actor isolated, because every call is a style write; the
/// `MPPositionPresenter` requirements are non-isolated and hop to the main actor with a `Task`, where the main-queue
/// async used to be.
///
/// A position update or clear that arrives while the map's style is not loaded cannot be written to the style yet.
/// `isStyleLoaded` is false while a style loads and also, briefly, while one of its sources loads, which includes
/// the blue dot's own sources right after an update. The request waits in `pendingRequest` and is applied when the
/// style is loaded again; only the latest one counts. `MBRouteRenderer` does the same for a route (SPEX-3083).
@MainActor
final class MBPositionPresenter: MPPositionPresenter {
    private weak var map: MapboxMap?

    /// The latest request not yet written to the style; see `submit`. `nil` when nothing is waiting.
    private var pendingRequest: PendingRequest?
    private var styleLoadedToken: AnyCancelable?
    private var sourceLoadedToken: AnyCancelable?

    private enum PendingRequest {
        case blueDot(BlueDot)
        case clear
    }

    /// What one `apply` asks for.
    private struct BlueDot {
        let position: CLLocationCoordinate2D
        let markerIcon: UIImage
        let markerBearing: Double
        let markerOpacity: Double
        let circleRadiusMeters: Double
        let circleFillColor: UIColor
        let circleStrokeColor: UIColor
        let circleStrokeWidth: Double
    }

    required init(map: MapboxMap?) {
        self.map = map
        // A waiting request is retried when a style finishes loading and when a source does: a source that was
        // loading on a loaded style turns `isStyleLoaded` back to true with no new `onStyleLoaded`. Mapbox delivers
        // both on the main thread, as `MBRouteRenderer` relies on too.
        styleLoadedToken = map?.onStyleLoaded.observe { [weak self] _ in
            MainActor.assumeIsolated { self?.applyPendingRequest() }
        }
        sourceLoadedToken = map?.onSourceDataLoaded.observe { [weak self] _ in
            MainActor.assumeIsolated { self?.applyPendingRequest() }
        }
    }

    private let srcBlueDotCircle = "SOURCE_MP_BLUEDOT_CIRCLE"
    private let srcBlueDotMarker = "SOURCE_MP_BLUEDOT_MARKER"
    private let layerBlueDotCircle = "LAYER_MP_BLUEDOT_CIRCLE"
    private let layerBlueDotMarker = "LAYER_MP_BLUEDOT_MARKER"

    private let blueDotIconId = "MP_BLUEDOT_ICON"
    private let blueDotCircleSizeId = "MP_BLUEDOT_CIRLCE_SIZE"

    /// The slot the blue dot layers live in — above "middle", where all other
    /// MapsIndoors content (including the route) is placed. These layers are created
    /// here rather than in `addMapsIndoorsLayers()`, so they are deliberately outside
    /// `Constants.slotForLayerId` (see its doc comment).
    ///
    /// `internal` rather than `private` so the slot-contract test can assert it is a
    /// valid slot — `Slot`'s string-literal init does not validate, so a typo compiles.
    static let blueDotSlot: Slot = "top"

    nonisolated func apply(
        position: CLLocationCoordinate2D,
        markerIcon: UIImage,
        markerBearing: Double,
        markerOpacity: Double,
        circleRadiusMeters: Double,
        circleFillColor: UIColor,
        circleStrokeColor: UIColor,
        circleStrokeWidth: Double
    ) {
        let blueDot = BlueDot(
            position: position,
            markerIcon: markerIcon,
            markerBearing: markerBearing,
            markerOpacity: markerOpacity,
            circleRadiusMeters: circleRadiusMeters,
            circleFillColor: circleFillColor,
            circleStrokeColor: circleStrokeColor,
            circleStrokeWidth: circleStrokeWidth)
        Task { @MainActor [weak self] in
            self?.submit(.blueDot(blueDot))
        }
    }

    /// Takes a request on the main actor: it replaces any request still waiting, and is written to the style now if
    /// the style is loaded.
    private func submit(_ request: PendingRequest) {
        pendingRequest = request
        applyPendingRequest()
    }

    /// Writes the waiting request to the style, if the style is loaded. Called by `submit` and when a style or source
    /// finishes loading.
    ///
    /// `map` is fetched here, not bound by the caller: it is a weak var, and binding it across the hop would let the
    /// dispatched closure outlive the map.
    private func applyPendingRequest() {
        guard let request = pendingRequest, let map, map.isStyleLoaded else { return }
        pendingRequest = nil
        switch request {
        case .blueDot(let blueDot):
            applyBlueDotUpdate(map: map, blueDot: blueDot)
        case .clear:
            hideBlueDot(on: map)
        }
    }

    private func applyBlueDotUpdate(map: MapboxMap, blueDot: BlueDot) {
        let position = blueDot.position
        let markerIcon = blueDot.markerIcon
        let markerOpacity = blueDot.markerOpacity
        let markerBearing = blueDot.markerBearing
        let circleRadiusMeters = blueDot.circleRadiusMeters
        let circleFillColor = blueDot.circleFillColor
        let circleStrokeColor = blueDot.circleStrokeColor
        let circleStrokeWidth = blueDot.circleStrokeWidth

        addSourcesAndLayersIfNotPresent()

        // No moveLayer here: the layers' "top" slot decides render order, so a
        // positional move is redundant. Each step is also caught independently: a
        // throw in one (e.g. an updateLayer on a layer that failed to create) must
        // not skip the source and icon updates that actually place and draw the dot.
        do {
            try map.updateLayer(withId: layerBlueDotCircle, type: CircleLayer.self) { circleLayer in
                circleLayer.visibility = .constant(.visible)
                // The colours carry the display rule's opacity as their alpha, and Mapbox multiplies a colour's
                // alpha by the layer opacity, so the layer opacity stays 1. It was `1 - alpha`, which drew the
                // circle at alpha x (1 - alpha), and not at all at full opacity (SPEX-3134). Google draws the
                // colours as given.
                circleLayer.circleColor = .constant(StyleColor(circleFillColor))
                circleLayer.circleOpacity = .constant(1)
                circleLayer.circleStrokeColor = .constant(StyleColor(circleStrokeColor))
                circleLayer.circleStrokeOpacity = .constant(1)
                circleLayer.circleStrokeWidth = .constant(circleStrokeWidth)
                circleLayer.slot = Self.blueDotSlot
                circleLayer.circleEmissiveStrength = .constant(1.0)
            }
        } catch {
            MPLog.mapbox.error("Error updating blue dot circle layer: " + error.localizedDescription)
        }

        do {
            try map.updateLayer(withId: layerBlueDotMarker, type: SymbolLayer.self) { markerLayer in
                markerLayer.visibility = .constant(.visible)
                markerLayer.iconOpacity = .constant(markerOpacity)
                markerLayer.iconRotate = .constant(markerBearing)
                markerLayer.iconImage = .expression(Exp(.image) { Exp(.literal) { blueDotIconId } })
                markerLayer.iconRotationAlignment = .constant(.map)
                markerLayer.iconPitchAlignment = .constant(.map)
                markerLayer.iconAllowOverlap = .constant(true)
                markerLayer.textAllowOverlap = .constant(true)
                markerLayer.slot = Self.blueDotSlot
            }
        } catch {
            MPLog.mapbox.error("Error updating blue dot marker layer: " + error.localizedDescription)
        }

        let circleSize = circleRadiusMeters / (cos(position.latitude * (.pi / 180)) * 0.019)
        var bluedotFeature = Feature(geometry: .point(Point(position)))
        bluedotFeature.properties = [blueDotCircleSizeId: .number(circleSize)]

        map.updateGeoJSONSource(withId: srcBlueDotMarker, geoJSON: GeoJSONObject.feature(bluedotFeature))
        map.updateGeoJSONSource(withId: srcBlueDotCircle, geoJSON: GeoJSONObject.feature(bluedotFeature))

        do {
            try map.addImage(markerIcon, id: blueDotIconId, sdf: false)
        } catch {
            MPLog.mapbox.error("Error adding blue dot marker image: " + error.localizedDescription)
        }
    }

    nonisolated func clear() {
        Task { @MainActor [weak self] in
            self?.submit(.clear)
        }
    }

    /// Hides the blue dot on a loaded style: the body of `clear`, also run for a clear that waited for the style.
    private func hideBlueDot(on map: MapboxMap) {
        do {
            if map.layerExists(withId: layerBlueDotCircle) {
                try map.updateLayer(withId: layerBlueDotCircle, type: CircleLayer.self) { circleLayer in
                    circleLayer.visibility = .constant(.none)
                }
            }

            if map.layerExists(withId: layerBlueDotMarker) {
                try map.updateLayer(withId: layerBlueDotMarker, type: SymbolLayer.self) { markerLayer in
                    markerLayer.visibility = .constant(.none)
                }
            }
        } catch {}
    }

    private func addSourcesAndLayersIfNotPresent() {
        guard let map else { return }

        do {
            if map.sourceExists(withId: srcBlueDotCircle) == false {
                var source = GeoJSONSource(id: srcBlueDotCircle)
                source.data = .featureCollection(FeatureCollection(features: []))
                try map.addSource(source)
            }

            if map.layerExists(withId: layerBlueDotCircle) == false {
                var circleLayer = CircleLayer(id: layerBlueDotCircle, source: srcBlueDotCircle)
                circleLayer.circlePitchAlignment = .constant(.map)
                circleLayer.circlePitchScale = .constant(.map)

                let stops: [Double: Exp] = [
                    1: Exp(.product) {
                        MBRenderer.zoom22Scale
                        Exp(.get) { Exp(.literal) { blueDotCircleSizeId } }
                    },

                    22: Exp(.get) { Exp(.literal) { blueDotCircleSizeId } },
                ]

                circleLayer.circleRadius = .expression(
                    Exp(.interpolate) {
                        Exp(.exponential) { 2 }
                        Exp(.zoom)
                        stops
                    }
                )

                circleLayer.slot = Self.blueDotSlot
                // Anchor above the top-most existing MapsIndoors layer, not TILE_LAYER
                // (the bottom-most). On a slot-aware style the "top" slot already orders
                // the dot above "middle"; but on a style with no slots — reachable via
                // useMapsIndoorsStyle(false) or offline — insertion order is all there is,
                // and .above(TILE_LAYER) would leave the route drawing over the dot
                // (SPEX-2354/SPEX-2355). If no MapsIndoors layer exists yet, add unpositioned.
                if let anchor = topMostMapsIndoorsLayerId(in: map) {
                    try map.addLayer(circleLayer, layerPosition: .above(anchor))
                } else {
                    try map.addLayer(circleLayer)
                }
            }

            if map.sourceExists(withId: srcBlueDotMarker) == false {
                var source = GeoJSONSource(id: srcBlueDotMarker)
                source.data = .featureCollection(FeatureCollection(features: []))
                try map.addSource(source)
            }

            if map.layerExists(withId: layerBlueDotMarker) == false {
                var markerLayer = SymbolLayer(id: layerBlueDotMarker, source: srcBlueDotMarker)
                markerLayer.slot = Self.blueDotSlot
                try map.addLayer(markerLayer, layerPosition: .above(layerBlueDotCircle))
            }
        } catch {
            MPLog.mapbox.error("Error attempting to create blue dot sources and layers: " + error.localizedDescription)
        }
    }

    /// The top-most MapsIndoors layer currently in the style, in render/insertion order,
    /// or nil if none exist yet. `allLayerIdentifiers` is bottom-to-top, so the last match
    /// is the highest. Membership is decided by the slot registry — the authoritative set
    /// of MapsIndoors layer ids — so basemap layers are never picked as the anchor.
    private func topMostMapsIndoorsLayerId(in map: MapboxMap) -> String? {
        map.allLayerIdentifiers.last { Constants.slotForLayerId.keys.contains($0.id) }?.id
    }
}
