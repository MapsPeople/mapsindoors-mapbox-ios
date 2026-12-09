import Combine
import Foundation
@preconcurrency import MapboxMaps
import MapsIndoors
@_spi(Private) import MapsIndoorsCore
import UIKit

private class InfoWindowTapRecognizer: UITapGestureRecognizer {
    var modelId = String()
}

/// The subset of `MapboxMap`'s style-image API the renderer needs, abstracted so
/// tests can inject a stand-in that throws on demand. `MapboxMap` satisfies it by
/// forwarding to its own `addImage`.
protocol MBStyleImaging: AnyObject {
    func registerImage(_ image: UIImage, id: String) throws
    func registerImage(_ image: UIImage, id: String, stretchX: [ImageStretches], stretchY: [ImageStretches], content: ImageContent) throws
}

extension MapboxMap: MBStyleImaging {
    func registerImage(_ image: UIImage, id: String) throws {
        try addImage(image, id: id)
    }

    func registerImage(_ image: UIImage, id: String, stretchX: [ImageStretches], stretchY: [ImageStretches], content: ImageContent) throws {
        try addImage(image, id: id, stretchX: stretchX, stretchY: stretchY, content: content)
    }
}

/// The subset of `MapboxMap`'s GeoJSON-source API a render commits its features through, abstracted so tests can
/// read back what a render produced: Mapbox does not hand a GeoJSON source's data back through the style API once
/// it has been updated. `MapboxMap` satisfies it by forwarding to its own `updateGeoJSONSource`.
protocol MBGeoJSONSourceCommitting: AnyObject {
    func commitGeoJSON(_ geoJSON: GeoJSONObject, toSourceWithId id: String)
}

extension MapboxMap: MBGeoJSONSourceCommitting {
    func commitGeoJSON(_ geoJSON: GeoJSONObject, toSourceWithId id: String) {
        updateGeoJSONSource(withId: id, geoJSON: geoJSON)
    }
}

@MainActor
class MBRenderer {
    /// The scale of an object relative to being zoomed out to zoom level 1 (from zoom level 22) 1/(2^22)
    static let zoom22Scale: Double = 1 / pow(2, 22)

    private weak var map: MapboxMap?

    /// Style image registry used by the image-registration path. Defaults to `map`;
    /// injectable so tests can drive a stand-in that fails on a chosen image.
    weak var styleImaging: MBStyleImaging?
    /// Where a render commits its features. Defaults to `map`; injectable so tests can read back the features a
    /// render produced, per source.
    weak var sourceCommitting: MBGeoJSONSourceCommitting?
    private var _geoJsonSource: GeoJSONSource?
    private var _geometryGeoJsonSource: GeoJSONSource?
    private var _geoJsonSourceNoCollision: GeoJSONSource?
    private var _model3dGeoJsonSource: GeoJSONSource?
    private var _extrusionGeoJsonSource: GeoJSONSource?
    private var _wallsGeoJsonSource: GeoJSONSource?
    private var _clippingSource: GeoJSONSource?
    private weak var mapView: MapView?

    private var _lastModels = Set<AnyHashable>()
    nonisolated(unsafe) private var lock = UnfairLock()

    // Dictionary to store created info windows
    /// Internal rather than `private` so tests can reach a presented info window's annotation, and remove one the way a
    /// floor change does.
    var infoWindows = [String: ViewAnnotation]()

    /// The location whose info window VoiceOver focus last moved to, so focus moves once per selection: not again
    /// when the window is re-created (floor change and back, a filter, a zoom range) or scrolls back on screen.
    /// Cleared when that location is rendered unselected (SPEX-2065). Stored on the provider, which outlives this
    /// renderer across style loads, so a new renderer does not take focus again for the same selection.
    private(set) var focusedInfoWindowModelId: String? {
        get { provider?.focusedInfoWindowModelId }
        set { provider?.focusedInfoWindowModelId = newValue }
    }

    private weak var provider: MapBoxProvider?

    // `nonisolated(unsafe)`: cancelled in `deinit`, which cannot be isolated; otherwise main-actor only.
    nonisolated(unsafe) private var onImageUnusedCancelable: Cancelable?

    init(mapView: MapView?, provider: MapBoxProvider?) {
        map = mapView?.mapboxMap
        styleImaging = map
        sourceCommitting = map
        self.provider = provider
        self.mapView = mapView

        onImageUnusedCancelable = map?.onStyleImageRemoveUnused.observe { [weak self] image in
            Task { @MainActor [weak self] in
                self?.evictUnusedImage(withId: image.imageId)
            }
        }

        map?.addMapsIndoorsLayers()

        do {
            try setupGeoJsonSource()
            try configureFlatLabelsLayer()
            try configureGraphicLabelsLayer()
            try configureMarkerLayer(layerId: Constants.LayerIDs.markerLayer)
            try configureMarkerLayer(layerId: Constants.LayerIDs.markerNoCollisionLayer)
            try configurePolygonLayers()
            try configureFloorPlanLayer()
            try configure2DModelLayer()
            try configure2DModelElevatedLayer()
            try configure3DModelLayer()
            try configureWallExtrusionLayer()
            try configureFeatureExtrusionLayer()
        } catch {
            MPLog.mapbox.error("Error setting up some layer/source: \(error.localizedDescription)")
        }

        configureForCollisionHandling(overlap: collisionHandling)
    }

    deinit {
        onImageUnusedCancelable?.cancel()
        let annotations = Array(infoWindows.values)
        Task { @MainActor in
            for annotation in annotations {
                annotation.remove()
            }
        }
    }

    /// Proactively releases the style-image observer and removes any
    /// `ViewAnnotation`s this renderer attached to the host `MapView`.
    /// Prefer this over relying on `deinit` so teardown runs on the main
    /// actor rather than whichever thread happens to release the last
    /// strong reference.
    func cleanup() {
        onImageUnusedCancelable?.cancel()
        onImageUnusedCancelable = nil
        let annotations = Array(infoWindows.values)
        infoWindows.removeAll()
        guard mapView != nil else { return }
        for annotation in annotations {
            annotation.remove()
        }
    }

    private func setupGeoJsonSource() throws {
        _geoJsonSource = GeoJSONSource(id: Constants.SourceIDs.geoJsonSource)
        _geoJsonSource?.data = nil
        _geoJsonSource?.tolerance = 0.2
        try map?.addSource(_geoJsonSource!)

        _geoJsonSourceNoCollision = GeoJSONSource(id: Constants.SourceIDs.geoJsonNoCollisionSource)
        _geoJsonSourceNoCollision?.data = nil
        _geoJsonSourceNoCollision?.tolerance = 0.2
        try map?.addSource(_geoJsonSourceNoCollision!)

        _geometryGeoJsonSource = GeoJSONSource(id: Constants.SourceIDs.geoJsonGeometrySource)
        _geometryGeoJsonSource?.data = nil
        _geometryGeoJsonSource?.tolerance = 0.2
        try map?.addSource(_geometryGeoJsonSource!)

        _model3dGeoJsonSource = GeoJSONSource(id: Constants.SourceIDs.geoJsonSource3dModels)
        _model3dGeoJsonSource?.data = nil
        _model3dGeoJsonSource?.tolerance = 0.5
        try map?.addSource(_model3dGeoJsonSource!)

        _extrusionGeoJsonSource = Self.exactGeometrySource(id: Constants.SourceIDs.geoJsonSourceExtrusions)
        try map?.addSource(_extrusionGeoJsonSource!)

        _wallsGeoJsonSource = Self.exactGeometrySource(id: Constants.SourceIDs.geoJsonSourceWalls)
        try map?.addSource(_wallsGeoJsonSource!)

        _clippingSource = GeoJSONSource(id: Constants.SourceIDs.clippingSource)
        try map?.addSource(_clippingSource!)
    }

    /// A source for extrusions, cut without simplification at every zoom up to 22. Slope bands and wall
    /// outlines are fractions of a metre wide: simplified (`tolerance`) or overscaled from z18 tiles (the
    /// default `maxzoom`), they lose or change shape at lower zooms, and as tiles swap during a pan or zoom
    /// the extrusions flicker.
    nonisolated static func exactGeometrySource(id: String) -> GeoJSONSource {
        var source = GeoJSONSource(id: id)
        source.data = nil
        source.tolerance = 0
        source.maxzoom = 22
        return source
    }

    // MARK: Layers: adding and setting properties

    private func configureMarkerLayer(layerId: String) throws {
        let iconSize = MBRenderer.markerIconSizeValue(band: iconScaleZoomBand)
        try map?.updateLayer(withId: layerId, type: SymbolLayer.self) { layerUpdate in
            layerUpdate.filter = Exp(.eq) {
                Exp(.get) { Key.type.rawValue }
                Exp(.literal) { MPRenderedFeatureType.marker.rawValue }
            }

            layerUpdate.iconImage = .expression(
                Exp(.switchCase) {
                    Exp(.eq) {
                        Exp(.get) { Key.hasImage.rawValue }
                        true
                    }
                    Exp(.get) { Key.markerId.rawValue }
                    ""
                })
            layerUpdate.iconAnchor = .expression(Exp(.get) { Key.markerIconPlacement.rawValue })
            // Assigned unconditionally, but `nil` when no band is configured. `updateLayer` turns a
            // nil back into the layer property's Mapbox default, so the inactive state is the
            // untouched `icon-size` this layer had before the feature existed — not a neutral
            // expression the engine would evaluate every frame for every marker.
            layerUpdate.iconSize = iconSize

            // Only set the text if it's a floating label
            layerUpdate.textField = .expression(
                Exp(.switchCase) {
                    Exp(.eq) {
                        Exp(.get) { Key.labelType.rawValue }
                        Exp(.literal) { MPLabelType.floating.rawValue }
                    }
                    Exp(.get) { Key.markerLabel.rawValue }
                    ""
                })

            layerUpdate.textAnchor = .expression(Exp(.get) { Key.labelAnchor.rawValue })
            layerUpdate.textJustify = .constant(TextJustify.left)
            layerUpdate.textOffset = MBRenderer.markerTextOffsetValue(band: iconScaleZoomBand)
            layerUpdate.symbolSortKey = .expression(Exp(.subtract) { Exp(.get) { Key.markerGeometryArea.rawValue } })
            layerUpdate.textMaxWidth = .expression(Exp(.get) { Key.labelMaxWidth.rawValue })
            layerUpdate.textFont = .constant(["Open Sans Bold", "Arial Unicode MS Regular", "Arial Unicode MS Bold"])
            layerUpdate.textLetterSpacing = .constant(-0.01)

            // Never elevate POI symbols. `symbol-z-elevate` lifts a symbol onto the rooftop of any
            // fill-extrusion beneath it, and that includes the base map's own 3D buildings, which a
            // fade (opacity or colour alpha) hides without removing. Under a pitched camera an icon
            // inside a tall tower then draws from roof height, far from its floor plan (SPEX-2617).
            // Written explicitly although `false` is Mapbox's default, so the contract lives here
            // and `MBRendererMarkerElevationTests` can pin it: deleting this line would otherwise
            // leave nothing that fails.
            layerUpdate.symbolZElevate = .constant(false)

            // text styling
            layerUpdate.textSize = .expression(Exp(.get) { Key.labelSize.rawValue })
            layerUpdate.textColor = .expression(Exp(.get) { Key.labelColor.rawValue })
            layerUpdate.textOpacity = .expression(Exp(.get) { Key.labelOpacity.rawValue })
            layerUpdate.textHaloColor = .expression(Exp(.get) { Key.labelHaloColor.rawValue })
            layerUpdate.textHaloWidth = .expression(Exp(.get) { Key.labelHaloWidth.rawValue })
            layerUpdate.textHaloBlur = .expression(Exp(.get) { Key.labelHaloBlur.rawValue })
        }
    }

    /// Base `icon-size` for a marker. The icon bitmap is rasterised at its final size before it is
    /// ever registered with the style, so at rest the layer draws it 1:1. Zoom-responsive scaling
    /// multiplies *this*, leaving the bitmap alone.
    nonisolated static let markerIconBaseSize: Double = 1.0

    /// Used when a feature carries no scaling factor. Neutral: the interpolation collapses to an
    /// identity and the icon renders at exactly the size it does without this feature.
    nonisolated static let neutralIconZoomFactor: Double = 1.0

    /// Converts a MapsIndoors zoom level to the zoom the Mapbox engine evaluates style expressions
    /// against. The two axes are one apart — ``MBCameraPosition`` reports MapsIndoors zoom as the
    /// engine's zoom plus one — so a band authored as 18→22 in the CMS has to become stops at 17→21
    /// here. Getting this wrong is silent: the icons still scale, just at the wrong zoom levels.
    nonisolated static func engineZoom(mapsIndoorsZoom: Double) -> Double {
        mapsIndoorsZoom - 1
    }

    /// The marker layer's `icon-size`, or `nil` when the solution has not configured a band.
    ///
    /// `nil` is the structural off switch. A neutral *expression* would be arithmetically identical
    /// but is not the same thing: it makes the engine evaluate a per-feature interpolation on every
    /// marker on every frame for solutions that never asked for the feature, and it changes what the
    /// layer holds for every existing customer. Assigning `nil` through `updateLayer` restores the
    /// property's default, which is what clears it on an active → inactive transition.
    nonisolated static func markerIconSizeValue(band: MPIconScaleZoomBand?) -> Value<Double>? {
        guard let band else { return nil }

        return .expression(markerIconSizeExpression(band: band))
    }

    /// Builds the marker layer's `icon-size`: flat at the base size up to the band's lower bound,
    /// then growing exponentially to `base × markerIconScale` at the upper bound.
    ///
    /// The interpolation has to sit at the *top level* and the multiplication inside the stop
    /// outputs. Mapbox rejects `["zoom"]` anywhere except as the direct input of a top-level `step`
    /// or `interpolate`, so the intuitive shape — multiplying an existing expression by an
    /// interpolation — is illegal and drops the whole layer.
    ///
    /// This deliberately does *not* reuse the curve from ``configure2DModelLayer``. That one is
    /// ground-scale: it shrinks by 2^-n as the camera pulls out, which is right for a model pinned
    /// to the floor and catastrophic for a marker, which would go sub-pixel at low zoom.
    ///
    /// Only called for a configured band; the absent case is `markerIconSizeValue`'s to handle.
    nonisolated static func markerIconSizeExpression(band: MPIconScaleZoomBand) -> Exp {
        let stops: [Double: Exp] = [
            engineZoom(mapsIndoorsZoom: band.zoomFrom): Exp(.literal) { markerIconBaseSize },
            engineZoom(mapsIndoorsZoom: band.zoomTo): Exp(.product) {
                Exp(.literal) { markerIconBaseSize }
                Exp(.number) {
                    Exp(.get) { Key.markerIconScale.rawValue }
                    neutralIconZoomFactor
                }
            },
        ]

        return Exp(.interpolate) {
            Exp(.exponential) { 2 }
            Exp(.zoom)
            stops
        }
    }

    /// The marker layers' `text-offset`, band-gated like ``markerIconSizeValue`` — except off is
    /// not `nil`: labels always need their offset, so off means the layer's original plain
    /// `labelOffset` read.
    nonisolated static func markerTextOffsetValue(band: MPIconScaleZoomBand?) -> Value<[Double]> {
        guard let band else { return .expression(Exp(.get) { Key.labelOffset.rawValue }) }

        return .expression(markerTextOffsetExpression(band: band))
    }

    /// `text-offset` for an active band: the resting offset gliding to the fully-grown-icon offset
    /// on the same exponential-2 curve as ``markerIconSizeExpression``, with the stops deliberately
    /// `min(1, band width)` engine zooms EARLIER. `icon-size` is re-evaluated per frame, but `text-offset` is a
    /// layout property the engine freezes at each integer-zoom re-layout — leading the curve makes
    /// every frozen value cover the icon through the *next* re-layout, trading mid-interval overlap
    /// for a bounded, transient outward gap. Stops clamp at engine zoom 0 (a negative stop traps
    /// Mapbox's stops builder); if clamping collapses the ordering the stops fall back unshifted.
    /// GL expressions cannot multiply an array by a scalar, so the scaled endpoint arrives as its
    /// own per-feature property (`labelOffsetScaled`).
    nonisolated static func markerTextOffsetExpression(band: MPIconScaleZoomBand) -> Exp {
        let iconFrom = engineZoom(mapsIndoorsZoom: band.zoomFrom)
        let iconTo = engineZoom(mapsIndoorsZoom: band.zoomTo)
        let lead = min(1.0, iconTo - iconFrom)
        var from = max(0, iconFrom - lead)
        var to = max(0, iconTo - lead)
        if to <= from {
            (from, to) = (iconFrom, iconTo)
        }
        return Exp(.interpolate) {
            Exp(.exponential) { 2 }
            Exp(.zoom)
            [
                from: labelOffsetStop(Key.labelOffset),
                to: labelOffsetStop(Key.labelOffsetScaled, fallback: Key.labelOffset),
            ]
        }
    }

    /// One interpolation stop reading a per-feature offset pair. The `array<number, 2>` assertion
    /// is load-bearing — a bare `get` types as `value`, which the engine refuses to interpolate.
    /// No `[0,0]` literal fallback: MapboxMaps' DictionaryEncoder corrupts a nested literal array to
    /// `[]` on the native set path, so the grown stop falls back to the resting offset instead.
    private nonisolated static func labelOffsetStop(_ key: Key, fallback: Key? = nil) -> Exp {
        Exp(.array) {
            "number"
            2
            if let fallback {
                Exp(.coalesce) {
                    Exp(.get) { key.rawValue }
                    Exp(.get) { fallback.rawValue }
                }
            } else {
                Exp(.get) { key.rawValue }
            }
        }
    }

    /// The band the marker layers' `icon-size` expression was last built from, or `nil` — the
    /// default — when the solution has not configured icon scaling and the marker layers carry no
    /// `icon-size` at all.
    ///
    /// The band becomes *literal* stop inputs inside the expression, so it cannot be re-bound the
    /// way a per-feature property can. A band arriving on a later sync has to re-set the layout
    /// property on every icon layer, which is what this observer does — in both directions.
    var iconScaleZoomBand: MPIconScaleZoomBand? {
        didSet {
            if oldValue != iconScaleZoomBand {
                applyMarkerIconScaling()
            }
        }
    }

    /// Re-applies — or removes — the `icon-size` and `text-offset` expressions on both marker
    /// layers after a band change, each property in its own update so one failing can't drop the other.
    ///
    /// Handles the active → inactive direction as well as the reverse: `markerIconSizeValue` returns
    /// `nil` for an absent band, and `updateLayer` resets a property assigned `nil` to its Mapbox
    /// default. Without that, turning scaling off in the CMS would leave the last expression baked
    /// into the layer until the map was rebuilt.
    ///
    /// Runs synchronously. `MBRenderer` is `@MainActor`-isolated and every writer of the band is
    /// already on the main actor, so deferring into a `Task` would only open a window in which the
    /// layers disagree with the band.
    private func applyMarkerIconScaling() {
        let iconSize = MBRenderer.markerIconSizeValue(band: iconScaleZoomBand)
        let textOffset = MBRenderer.markerTextOffsetValue(band: iconScaleZoomBand)
        for layerId in [Constants.LayerIDs.markerLayer, Constants.LayerIDs.markerNoCollisionLayer] {
            // Separate updates: `updateLayer` commits atomically, so a rejected text-offset must not drop icon-size too.
            do {
                try map?.updateLayer(withId: layerId, type: SymbolLayer.self) { $0.iconSize = iconSize }
            } catch {
                MPLog.mapbox.error("Error updating icon-size on \(layerId): \(error.localizedDescription)")
            }
            do {
                try map?.updateLayer(withId: layerId, type: SymbolLayer.self) { $0.textOffset = textOffset }
            } catch {
                MPLog.mapbox.error("Error updating text-offset on \(layerId): \(error.localizedDescription)")
            }
        }
    }

    private func configureFlatLabelsLayer() throws {
        try map?.updateLayer(withId: Constants.LayerIDs.flatLabelsLayer, type: SymbolLayer.self) { layerUpdate in
            layerUpdate.filter = Exp(.eq) {
                Exp(.get) { Key.labelType.rawValue }
                Exp(.literal) { MPLabelType.flat.rawValue }
            }

            layerUpdate.textField = .expression(Exp(.get) { Key.markerLabel.rawValue })
            layerUpdate.textAnchor = .constant(TextAnchor.center)
            layerUpdate.textJustify = .constant(TextJustify.center)
            layerUpdate.symbolSortKey = .expression(Exp(.subtract) { Exp(.get) { Key.markerGeometryArea.rawValue } })
            layerUpdate.textMaxWidth = .expression(Exp(.get) { Key.labelMaxWidth.rawValue })

            layerUpdate.textColor = .expression(Exp(.get) { Key.labelColor.rawValue })
            layerUpdate.textOpacity = .expression(Exp(.get) { Key.labelOpacity.rawValue })
            layerUpdate.textHaloColor = .expression(Exp(.get) { Key.labelHaloColor.rawValue })
            layerUpdate.textHaloWidth = .expression(Exp(.get) { Key.labelHaloWidth.rawValue })
            layerUpdate.textHaloBlur = .expression(Exp(.get) { Key.labelHaloBlur.rawValue })

            layerUpdate.textFont = .constant(["Open Sans Bold", "Arial Unicode MS Regular"])
            layerUpdate.textLetterSpacing = .constant(-0.01)

            layerUpdate.iconAllowOverlap = .constant(true)
            layerUpdate.textAllowOverlap = .constant(true)
            layerUpdate.iconOptional = .constant(false)
            layerUpdate.textOptional = .constant(false)
            layerUpdate.textPitchAlignment = .constant(.map)
            layerUpdate.textRotationAlignment = .constant(.map)
            layerUpdate.symbolPlacement = .constant(.point)

            layerUpdate.textRotate = .expression(Exp(.get) { Key.labelBearing.rawValue })

            let stops: [Double: Exp] = [
                1: Exp(.product) {
                    Exp(.literal) { MBRenderer.zoom22Scale }
                    Exp(.get) { Key.labelSize.rawValue }
                },
                22: Exp(.product) {
                    Exp(.literal) { 1 }
                    Exp(.get) { Key.labelSize.rawValue }
                },
                23: Exp(.product) {
                    Exp(.literal) { 2 }
                    Exp(.get) { Key.labelSize.rawValue }
                },
                24: Exp(.product) {
                    Exp(.literal) { 4 }
                    Exp(.get) { Key.labelSize.rawValue }
                },
                25: Exp(.product) {
                    Exp(.literal) { 8 }
                    Exp(.get) { Key.labelSize.rawValue }
                },
            ]

            layerUpdate.textSize = .expression(
                Exp(.interpolate) {
                    Exp(.exponential) { 2 }
                    Exp(.zoom)
                    stops
                }
            )
        }
    }

    private func configureGraphicLabelsLayer() throws {
        try map?.updateLayer(withId: Constants.LayerIDs.graphicLabelsLayer, type: SymbolLayer.self) { layerUpdate in
            layerUpdate.filter = Exp(.eq) {
                Exp(.get) { Key.labelType.rawValue }
                Exp(.literal) { MPLabelType.graphic.rawValue }
            }

            layerUpdate.iconImage = .expression(
                Exp(.switchCase) {
                    Exp(.eq) {
                        Exp(.get) { Key.hasImage.rawValue }
                        true
                    }
                    Exp(.get) { Key.labelGraphicId.rawValue }
                    ""
                })

            layerUpdate.textField = .expression(Exp(.get) { Key.markerLabel.rawValue })
            layerUpdate.textAnchor = .constant(TextAnchor.center)
            layerUpdate.textJustify = .constant(TextJustify.center)
            layerUpdate.symbolSortKey = .expression(Exp(.subtract) { Exp(.get) { Key.markerGeometryArea.rawValue } })
            layerUpdate.textMaxWidth = .expression(Exp(.get) { Key.labelMaxWidth.rawValue })

            layerUpdate.textSize = .expression(Exp(.get) { Key.labelSize.rawValue })
            layerUpdate.textColor = .expression(Exp(.get) { Key.labelColor.rawValue })
            layerUpdate.textOpacity = .expression(Exp(.get) { Key.labelOpacity.rawValue })
            layerUpdate.textHaloColor = .expression(Exp(.get) { Key.labelHaloColor.rawValue })
            layerUpdate.textHaloWidth = .expression(Exp(.get) { Key.labelHaloWidth.rawValue })
            layerUpdate.textHaloBlur = .expression(Exp(.get) { Key.labelHaloBlur.rawValue })

            layerUpdate.textFont = .constant(["Open Sans Bold", "Arial Unicode MS Regular"])
            layerUpdate.textLetterSpacing = .constant(-0.01)

            layerUpdate.symbolPlacement = .constant(.point)

            layerUpdate.iconTextFit = .constant(.both)
            layerUpdate.iconAllowOverlap = .constant(true)
            layerUpdate.textAllowOverlap = .constant(true)
            layerUpdate.iconOptional = .constant(false)
            layerUpdate.textOptional = .constant(false)
            layerUpdate.iconIgnorePlacement = .constant(false)
            layerUpdate.textIgnorePlacement = .constant(false)
        }
    }

    private func configurePolygonLayers() throws {
        try map?.updateLayer(withId: Constants.LayerIDs.polygonFillLayer, type: FillLayer.self) { layerUpdate in
            layerUpdate.fillColor = .expression(Exp(.get) { Key.polygonFillcolor.rawValue })
            layerUpdate.fillOpacity = .expression(Exp(.get) { Key.polygonFillOpacity.rawValue })
            layerUpdate.fillSortKey = .expression(Exp(.subtract) { Exp(.get) { Key.polygonArea.rawValue } })

            layerUpdate.filter = Exp(.any) {
                Exp(.eq) {
                    Exp(.get) { Key.type.rawValue }
                    Exp(.literal) { MPRenderedFeatureType.polygon.rawValue }
                }
                Exp(.eq) {
                    Exp(.get) { Key.type.rawValue }
                    Exp(.literal) { MPRenderedFeatureType.model2d.rawValue }
                }
            }
        }

        try map?.updateLayer(withId: Constants.LayerIDs.polygonLineLayer, type: LineLayer.self) { layerUpdate in
            layerUpdate.lineColor = .expression(Exp(.get) { Key.polygonStrokeColor.rawValue })
            layerUpdate.lineOpacity = .expression(Exp(.get) { Key.polygonStrokeOpacity.rawValue })
            layerUpdate.lineWidth = .expression(Exp(.get) { Key.polygonStrokeWidth.rawValue })
            layerUpdate.lineJoin = .constant(.round)

            layerUpdate.filter = Exp(.any) {
                Exp(.eq) {
                    Exp(.get) { Key.type.rawValue }
                    Exp(.literal) { MPRenderedFeatureType.polygon.rawValue }
                }
                Exp(.eq) {
                    Exp(.get) { Key.type.rawValue }
                    Exp(.literal) { MPRenderedFeatureType.model2d.rawValue }
                }
            }
        }
    }

    /// A floor plan is shown when its zoom range held the zoom its view model was produced at. A zoom at the same centre
    /// produces no view model until the camera stops, so the filter also shows a floor plan from the first whole zoom
    /// level of its range: Mapbox evaluates `zoom` in a filter at whole levels only, and a floor plan's range starts at a
    /// whole level. A distant tile in a pitched view is drawn at a lower zoom, which can only hide one. Leaving the
    /// range, a floor plan goes with the next view model, as before.
    nonisolated static var floorPlanFilter: Exp {
        Exp(.all) {
            Exp(.eq) {
                Exp(.get) { Key.type.rawValue }
                Exp(.literal) { MPRenderedFeatureType.floorplan.rawValue }
            }
            Exp(.any) {
                Exp(.eq) {
                    Exp(.get) { Key.floorPlanInRange.rawValue }
                    true
                }
                Exp(.gte) {
                    Exp(.zoom)
                    Exp(.get) { Key.floorPlanZoomFrom.rawValue }
                }
            }
        }
    }

    private func configureFloorPlanLayer() throws {
        try map?.updateLayer(withId: Constants.LayerIDs.floorPlanFillLayer, type: FillLayer.self) { layerUpdate in
            layerUpdate.fillColor = .expression(Exp(.get) { Key.floorPlanFillColor.rawValue })
            layerUpdate.fillOpacity = .expression(Exp(.get) { Key.floorPlanFillOpacity.rawValue })

            layerUpdate.filter = Self.floorPlanFilter
        }

        try map?.updateLayer(withId: Constants.LayerIDs.floorPlanLineLayer, type: LineLayer.self) { layerUpdate in
            layerUpdate.lineColor = .expression(Exp(.get) { Key.floorPlanStrokeColor.rawValue })
            layerUpdate.lineOpacity = .expression(Exp(.get) { Key.floorPlanStrokeOpacity.rawValue })
            layerUpdate.lineWidth = .expression(Exp(.get) { Key.floorPlanStrokeWidth.rawValue })
            layerUpdate.lineJoin = .constant(.round)

            layerUpdate.filter = Self.floorPlanFilter
        }
    }

    private func configure2DModelLayer() throws {
        try map?.updateLayer(withId: Constants.LayerIDs.model2DLayer, type: SymbolLayer.self) { layerUpdate in
            layerUpdate.iconAllowOverlap = .constant(true)
            layerUpdate.textAllowOverlap = .constant(true)
            layerUpdate.iconImage = .expression(Exp(.get) { Key.model2dId.rawValue })
            layerUpdate.iconRotate = .expression(Exp(.get) { Key.model2dBearing.rawValue })
            layerUpdate.iconPitchAlignment = .constant(.map)
            layerUpdate.iconRotationAlignment = .constant(.map)

            let stops: [Double: Exp] = [
                1: Exp(.product) {
                    Exp(.literal) { MBRenderer.zoom22Scale }
                    Exp(.get) { Key.model2DScale.rawValue }
                },
                22: Exp(.product) {
                    Exp(.literal) { 1 }
                    Exp(.get) { Key.model2DScale.rawValue }
                },
                23: Exp(.product) {
                    Exp(.literal) { 2 }
                    Exp(.get) { Key.model2DScale.rawValue }
                },
                24: Exp(.product) {
                    Exp(.literal) { 4 }
                    Exp(.get) { Key.model2DScale.rawValue }
                },
                25: Exp(.product) {
                    Exp(.literal) { 8 }
                    Exp(.get) { Key.model2DScale.rawValue }
                },
            ]

            layerUpdate.iconSize = .expression(
                Exp(.interpolate) {
                    Exp(.exponential) { 2 }
                    Exp(.zoom)
                    stops
                }
            )

            layerUpdate.filter = Exp(.all) {
                Exp(.eq) {
                    Exp(.get) { Key.type.rawValue }
                    Exp(.literal) { MPRenderedFeatureType.model2d.rawValue }
                }
                Exp(.eq) {
                    Exp(.get) { Key.model2DIsElevated.rawValue }
                    false
                }
            }
        }
    }

    private func configure2DModelElevatedLayer() throws {
        try map?.updateLayer(withId: Constants.LayerIDs.model2DElevatedLayer, type: SymbolLayer.self) { layerUpdate in
            layerUpdate.iconAllowOverlap = .constant(true)
            layerUpdate.textAllowOverlap = .constant(true)
            layerUpdate.iconImage = .expression(Exp(.get) { Key.model2dId.rawValue })
            layerUpdate.iconRotate = .expression(Exp(.get) { Key.model2dBearing.rawValue })
            layerUpdate.iconPitchAlignment = .constant(.map)
            layerUpdate.iconRotationAlignment = .constant(.map)

            layerUpdate.symbolZElevate = .constant(true)

            let stops: [Double: Exp] = [
                1: Exp(.product) {
                    Exp(.literal) { MBRenderer.zoom22Scale }
                    Exp(.get) { Key.model2DScale.rawValue }
                },
                22: Exp(.product) {
                    Exp(.literal) { 1 }
                    Exp(.get) { Key.model2DScale.rawValue }
                },
                23: Exp(.product) {
                    Exp(.literal) { 2 }
                    Exp(.get) { Key.model2DScale.rawValue }
                },
                24: Exp(.product) {
                    Exp(.literal) { 4 }
                    Exp(.get) { Key.model2DScale.rawValue }
                },
                25: Exp(.product) {
                    Exp(.literal) { 8 }
                    Exp(.get) { Key.model2DScale.rawValue }
                },
            ]

            layerUpdate.iconSize = .expression(
                Exp(.interpolate) {
                    Exp(.exponential) { 2 }
                    Exp(.zoom)
                    stops
                }
            )

            layerUpdate.filter = Exp(.all) {
                Exp(.eq) {
                    Exp(.get) { Key.type.rawValue }
                    Exp(.literal) { MPRenderedFeatureType.model2d.rawValue }
                }
                Exp(.eq) {
                    Exp(.get) { Key.model2DIsElevated.rawValue }
                    true
                }
            }
        }
    }

    private func configure3DModelLayer() throws {
        try map?.updateLayer(withId: Constants.LayerIDs.model3DLayer, type: ModelLayer.self) { layerUpdate in
            layerUpdate.modelId = .expression(Exp(.get) { Key.model3dId.rawValue })
            layerUpdate.modelScale = .expression(Exp(.get) { Key.model3DScale.rawValue })
            layerUpdate.modelRotation = .expression(Exp(.get) { Key.model3DRotation.rawValue })
            layerUpdate.modelType = .constant(.common3d)

            // A model is shown when its zoom range held the zoom its view model was produced at. A zoom at the same
            // centre produces no view model until the camera stops, so the filter also shows a model at the whole
            // zoom levels that lie inside its range. Mapbox evaluates `zoom` in a filter at whole levels only, so a
            // level counts when all of it, up to the next level, is inside: this part never shows a model outside its
            // range, it only shows one before the gesture ends. Leaving the range, a model goes with the next view
            // model, as before. In a pitched view distant tiles are drawn at a lower zoom, so this holds because
            // `apply3DModel` leaves out a model above its range: below it, a lower zoom can only hide one.
            layerUpdate.filter = Exp(.all) {
                Exp(.eq) {
                    Exp(.get) { Key.type.rawValue }
                    Exp(.literal) { MPRenderedFeatureType.model3d.rawValue }
                }
                Exp(.any) {
                    Exp(.eq) {
                        Exp(.get) { Key.model3DInRange.rawValue }
                        true
                    }
                    Exp(.all) {
                        Exp(.gte) {
                            Exp(.zoom)
                            Exp(.get) { Key.model3DZoomFrom.rawValue }
                        }
                        Exp(.lte) {
                            Exp(.zoom)
                            Exp(.subtract) {
                                Exp(.get) { Key.model3DZoomTo.rawValue }
                                1
                            }
                        }
                    }
                }
            }
        }
    }

    private func configureWallExtrusionLayer() throws {
        try map?.updateLayer(withId: Constants.LayerIDs.wallExtrusionLayer, type: FillExtrusionLayer.self) { layerUpdate in
            layerUpdate.fillExtrusionColor = .expression(Exp(.get) { Key.wallExtrusionColor.rawValue })
            layerUpdate.fillExtrusionHeight = .expression(Exp(.get) { Key.wallExtrusionHeight.rawValue })

            layerUpdate.filter = Exp(.eq) {
                Exp(.get) { Key.type.rawValue }
                Exp(.literal) { MPRenderedFeatureType.wallExtrusion.rawValue }
            }
        }
    }

    private func configureFeatureExtrusionLayer() throws {
        try map?.updateLayer(withId: Constants.LayerIDs.featureExtrusionLayer, type: FillExtrusionLayer.self) { layerUpdate in
            layerUpdate.fillExtrusionColor = .expression(Exp(.get) { Key.featureExtrusionColor.rawValue })
            layerUpdate.fillExtrusionHeight = .expression(Exp(.get) { Key.featureExtrusionHeight.rawValue })

            layerUpdate.filter = Exp(.eq) {
                Exp(.get) { Key.type.rawValue }
                Exp(.literal) { MPRenderedFeatureType.featureExtrusion.rawValue }
            }
        }
    }

    // `modelCache` is `nonisolated(unsafe)` and is read/written from
    // off-MainActor task-group children inside `render()` under `lock`.
    // Flag-flip clears must take the same lock to avoid racing those readers.
    var isFeatureExtrusionsEnabled = false {
        didSet { if oldValue != isFeatureExtrusionsEnabled { lock.locked { modelCache.removeAll() } } }
    }

    var isWallExtrusionsEnabled = false {
        didSet { if oldValue != isWallExtrusionsEnabled { lock.locked { modelCache.removeAll() } } }
    }

    var is2dModelsEnabled = false {
        didSet { if oldValue != is2dModelsEnabled { lock.locked { modelCache.removeAll() } } }
    }

    var isFloorPlanEnabled = false {
        didSet { if oldValue != isFloorPlanEnabled { lock.locked { modelCache.removeAll() } } }
    }

    /// The zoom from which the clip layer cuts the base map's 3D models out of the venue outlines.
    ///
    /// With the `cliplayer` module the solution has asked for clipping at every zoom. Without it,
    /// clipping starts at the transition level, where MapsIndoors takes over from the base map.
    /// Above that level the base map's buildings are faded, but a fade keeps their geometry, and
    /// any z-elevated symbol over them (the elevated 2D-model layer) is still lifted onto their
    /// rooftops under a pitched camera. Clipping removes the geometry itself (SPEX-1816), as the
    /// Android SDK does since SPEX-1758. It reaches only inside the venue outlines, so a landmark
    /// model next to a venue is untouched; those are hidden through `show3dLandmarks` by
    /// `MapboxWorldTransitionHandler` (SPEX-3206).
    ///
    /// The transition level is in Mapbox zoom, the same unit as a layer's `minzoom`.
    nonisolated static func clipLayerMinZoom(isClipLayerModuleEnabled: Bool, transitionLevel: Int) -> Double {
        isClipLayerModuleEnabled ? 0 : Double(transitionLevel)
    }

    private var appliedClipLayerMinZoom: Double?

    /// Writes the clip layer's `minzoom`, skipping the write when it is already applied. The cache
    /// cannot go stale: the clip layer is persistent, so it keeps its `minzoom` across a style
    /// switch that keeps this renderer, and a full reload builds a new renderer with an empty cache.
    func applyClipLayerMinZoom(_ minZoom: Double) {
        // Without the layer the write would throw, and log, on every render.
        guard minZoom != appliedClipLayerMinZoom, let map, map.layerExists(withId: Constants.LayerIDs.clippingLayer) else { return }
        do {
            try map.updateLayer(withId: Constants.LayerIDs.clippingLayer, type: ClipLayer.self) { $0.minZoom = minZoom }
            appliedClipLayerMinZoom = minZoom
        } catch {
            MPLog.mapbox.error("Failed to set the clip layer's minzoom: \(error.localizedDescription)")
        }
    }

    var featureExtrusionOpacity: Double = 0 {
        didSet {
            if oldValue != featureExtrusionOpacity {
                let newValue = featureExtrusionOpacity
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    do {
                        try map?.updateLayer(withId: Constants.LayerIDs.featureExtrusionLayer, type: FillExtrusionLayer.self) { layer in
                            layer.fillExtrusionOpacity = .constant(newValue)
                        }
                    } catch {}
                }
            }
        }
    }

    var wallExtrusionOpacity: Double = 0 {
        didSet {
            if oldValue != wallExtrusionOpacity {
                let newValue = wallExtrusionOpacity
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    do {
                        try map?.updateLayer(withId: Constants.LayerIDs.wallExtrusionLayer, type: FillExtrusionLayer.self) { layer in
                            layer.fillExtrusionOpacity = .constant(newValue)
                        }
                    } catch {}
                }
            }
        }
    }

    var collisionHandling: MPCollisionHandling = .allowOverLap {
        didSet {
            if oldValue != collisionHandling {
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    configureForCollisionHandling(overlap: collisionHandling)
                }
            }
        }
    }

    // MARK: Collision handling

    struct MBOverlapSettings {
        var iconAllowOverlap: Bool
        var textAllowOverlap: Bool
        var iconOptional: Bool
        var textOptional: Bool
    }

    private func configureForCollisionHandling(overlap: MPCollisionHandling) {
        let settings =
            switch overlap {
            case .removeIconFirst:
                MBOverlapSettings(iconAllowOverlap: false, textAllowOverlap: false, iconOptional: true, textOptional: false)
            case .removeLabelFirst:
                MBOverlapSettings(iconAllowOverlap: false, textAllowOverlap: false, iconOptional: false, textOptional: true)
            case .removeIconAndLabel:
                MBOverlapSettings(iconAllowOverlap: false, textAllowOverlap: false, iconOptional: false, textOptional: false)
            case .allowOverLap:
                MBOverlapSettings(iconAllowOverlap: true, textAllowOverlap: true, iconOptional: false, textOptional: false)
            @unknown default:
                MBOverlapSettings(iconAllowOverlap: true, textAllowOverlap: true, iconOptional: false, textOptional: false)  // As default .allowOverlap
            }

        do {
            try updateLayerOverlapSettings(settings)
        } catch {
            MPLog.mapbox.error("Error updating layer: \(error.localizedDescription)")
        }
    }

    private func updateLayerOverlapSettings(_ settings: MBOverlapSettings) throws {
        try map?.updateLayer(withId: Constants.LayerIDs.markerLayer, type: SymbolLayer.self) { layer in
            layer.iconAllowOverlap = .constant(settings.iconAllowOverlap)
            layer.textAllowOverlap = .constant(settings.textAllowOverlap)
            layer.iconOptional = .constant(settings.iconOptional)
            layer.textOptional = .constant(settings.textOptional)
        }

        try map?.updateLayer(withId: Constants.LayerIDs.markerNoCollisionLayer, type: SymbolLayer.self) { layer in
            layer.iconAllowOverlap = .constant(true)
            layer.textAllowOverlap = .constant(true)
            layer.iconOptional = .constant(false)
            layer.textOptional = .constant(false)
        }
    }

    // MARK: Rendering and updating source

    var customInfoWindow: MPCustomInfoWindow?
    private static let infoWindowPrefix = "viewAnnotation"

    /// Finds the location a selected model's info window is for. Reads the shared instance's locations; tests
    /// replace it so an info window can be rendered without a loaded solution.
    var locationLookup: (String) -> MPLocation? = { MPMapsIndoors.shared.locationWith(locationId: $0) }

    private func setupInfoWindowTapRecognizer(infoWindowView: UIView, modelId: String) {
        let recognizer = InfoWindowTapRecognizer(target: self, action: #selector(onInfoWindowTapped(sender:)))
        recognizer.modelId = modelId
        infoWindowView.addGestureRecognizer(recognizer)
    }

    @objc private func onInfoWindowTapped(sender: InfoWindowTapRecognizer) {
        provider?.onInfoWindowTapped(locationId: sender.modelId)
    }

    private func removeOldModels(models: [any MPViewModel]) async {
        let modelsNoLongerInView = _lastModels.subtracting(models as! [AnyHashable])
        for model in modelsNoLongerInView {
            if let viewModel = model as? (any MPViewModel) {
                await removeInfoWindow(for: viewModel)
            }
        }
        _lastModels.removeAll(keepingCapacity: false)
    }

    func invalidateRenderCache() {
        imagesAdded.removeAll()
        // `modelCache` is `nonisolated(unsafe)` and is read/written from
        // off-MainActor task-group children inside `render()` under `lock`.
        // The clear must take the same lock to avoid racing those readers.
        self.lock.locked { self.modelCache.removeAll() }
    }

    // LRU cache for storing computed GeoJSON -> Mapbox Feature results, as a heuristic to optimize the rendering pipeline's performance.
    nonisolated(unsafe) private var modelCache = LRUCache<String, ([Feature], [Feature], [Feature], [Feature], [Feature], [Feature])>(countLimit: 10_000)

    /// Value-typed inputs for the parallel fan-out. Built on MainActor so the
    /// task-group children never touch the `any MPViewModel` existentials and
    /// cannot race on their refcounts.
    private struct ModelInputs: Sendable {
        let cacheKey: String
        let markerFeature: Feature?
        let markerIsCollidable: Bool
        let polygonFeature: Feature?
        let floorPlanFeature: Feature?
        let model2DFeature: Feature?
        let model2DGeometryFeature: Feature?
        let model3DFeature: Feature?
        let wallExtrusionFeature: Feature?
        let featureExtrusionFeature: Feature?
    }

    /// Test instrumentation: the peak number of `render` bodies running
    /// concurrently. The provider serializes renders, so this must never exceed
    /// 1 — `MapBoxProviderConcurrencyTests` asserts on it to prove the
    /// serialization barrier holds under concurrent callers.
    private(set) var peakConcurrentRenders = 0
    private var activeRenders = 0

    /// Test instrumentation: awaited at the start of each model's task in `render(models:)`, with the model's index,
    /// so a test can make one task finish last and check that the sources still get the features in model order.
    var modelTaskWillStart: (@Sendable (Int) async -> Void)?

    @MainActor
    func render(models: [any MPViewModel]) async throws {
        activeRenders += 1
        peakConcurrentRenders = max(peakConcurrentRenders, activeRenders)
        defer { activeRenders -= 1 }

        try Task.checkCancellation()
        let startTime = DispatchTime.now()
        await self.removeOldModels(models: models)
        try Task.checkCancellation()

        // Snapshot phase: extract every Feature this render needs into a
        // Sendable value-typed array on MainActor. The parallel fan-out below
        // then operates exclusively on `ModelInputs` and never reaches back
        // into the `any MPViewModel` existentials.
        var inputs: [ModelInputs] = []
        inputs.reserveCapacity(models.count)
        for model in models {
            inputs.append(
                ModelInputs(
                    cacheKey: model.featureCacheKey,
                    markerFeature: model.markerFeature,
                    markerIsCollidable: (model.marker?.properties[.isCollidable] as? Bool) ?? true,
                    polygonFeature: model.polygonFeature,
                    floorPlanFeature: isFloorPlanEnabled ? model.floorPlanFeature : nil,
                    model2DFeature: is2dModelsEnabled ? model.model2DFeature : nil,
                    model2DGeometryFeature: is2dModelsEnabled ? model.model2DGeometryFeature : nil,
                    model3DFeature: model.model3DFeature,
                    wallExtrusionFeature: isWallExtrusionsEnabled ? model.wallExtrusionFeature : nil,
                    featureExtrusionFeature: isFeatureExtrusionsEnabled ? model.featureExtrusionFeature : nil
                ))
        }

        try Task.checkCancellation()

        // MainActor-only side-effects, lifted out of the fan-out so the
        // task-group below holds no `any MPViewModel` captures. Images are
        // checked on feature-cache hits too: Mapbox evicts unused style images
        // (see `evictUnusedImage`) while a cached feature still references
        // them. Both calls are no-ops while the registered image is unchanged.
        for model in models {
            try Task.checkCancellation()
            await updateInfoWindow(for: model)
            try Task.checkCancellation()
            await updateImage(for: model)
            try Task.checkCancellation()
            await update2DModel(for: model)
        }

        try Task.checkCancellation()

        // Each task returns its model's index, so the features keep the order of `models`. Completion order would
        // let features with an equal `fill-sort-key` swap draw order from one render to the next.
        let modelTaskWillStart = self.modelTaskWillStart
        let generatedModels = try await withThrowingTaskGroup(of: (Int, ([Feature], [Feature], [Feature], [Feature], [Feature], [Feature])).self) { group -> [([Feature], [Feature], [Feature], [Feature], [Feature], [Feature])] in
            for (index, input) in inputs.enumerated() {
                _ = group.addTaskUnlessCancelled(priority: .userInitiated) { [weak self] in
                    await modelTaskWillStart?(index)
                    guard let self else { return (index, ([], [], [], [], [], [])) }

                    if let cacheHit = lock.locked({ self.modelCache[input.cacheKey] }) {
                        return (index, cacheHit)
                    }

                    try Task.checkCancellation()

                    var features = [Feature]()
                    var featuresGeometry = [Feature]()
                    var featuresNonCollision = [Feature]()
                    var featuresExtrusions = [Feature]()
                    var featuresWalls = [Feature]()
                    var features3DModels = [Feature]()

                    if let marker = input.markerFeature {
                        if input.markerIsCollidable == false {
                            /// Non-collidable markers go only to the non-collision source. Adding to both sources causes the collision layer to hide the marker while the non-collision layer renders it, making it visible but not tappable.
                            featuresNonCollision.append(marker)
                        } else {
                            features.append(marker)
                        }
                    }

                    try Task.checkCancellation()

                    if let polygon = input.polygonFeature {
                        featuresGeometry.append(polygon)
                    }

                    try Task.checkCancellation()

                    if let floorPlan = input.floorPlanFeature {
                        featuresGeometry.append(floorPlan)
                    }

                    try Task.checkCancellation()

                    if let model2D = input.model2DFeature,
                        let model2DGeometry = input.model2DGeometryFeature
                    {
                        features.append(model2D)
                        featuresGeometry.append(model2DGeometry)
                    }

                    try Task.checkCancellation()

                    if let model3D = input.model3DFeature {
                        features3DModels.append(model3D)
                    }

                    try Task.checkCancellation()

                    if let wallExtrusionLayer = input.wallExtrusionFeature {
                        featuresWalls.append(wallExtrusionLayer)
                    }

                    try Task.checkCancellation()

                    if let featureExtrusionLayer = input.featureExtrusionFeature {
                        featuresExtrusions.append(featureExtrusionLayer)
                    }

                    try Task.checkCancellation()

                    let result = (features, featuresGeometry, featuresNonCollision, featuresExtrusions, featuresWalls, features3DModels)

                    lock.locked { self.modelCache[input.cacheKey] = result }

                    return (index, result)
                }
            }

            try Task.checkCancellation()

            // Drained with `for try await` rather than `reduce(into:)`: the latter sends the group and its
            // accumulator through a non-Sendable closure, which strict checking flags; the loop keeps both here.
            var res = [([Feature], [Feature], [Feature], [Feature], [Feature], [Feature])?](repeating: nil, count: inputs.count)
            for try await (index, feature) in group {
                res[index] = feature
            }

            return res.compactMap { $0 }
        }

        await MainActor.run {
            _lastModels = Set(models.map { AnyHashable($0) })
        }

        var features = [Feature]()
        var featuresGeometry = [Feature]()
        var featuresNonCollision = [Feature]()
        var featuresExtrusions = [Feature]()
        var featuresWalls = [Feature]()
        var features3DModels = [Feature]()

        for x in generatedModels {
            features.append(contentsOf: x.0)
            featuresGeometry.append(contentsOf: x.1)
            featuresNonCollision.append(contentsOf: x.2)
            featuresExtrusions.append(contentsOf: x.3)
            featuresWalls.append(contentsOf: x.4)
            features3DModels.append(contentsOf: x.5)
        }

        // Equal sort keys use source order; keep overlapping clusters stable across emissions.
        featuresNonCollision.sort { lhs, rhs in
            guard case .string(let lhsID) = lhs.identifier, case .string(let rhsID) = rhs.identifier else { return false }
            return lhsID < rhsID
        }

        let elapsedTimeInNanoSec = DispatchTime.now().uptimeNanoseconds - startTime.uptimeNanoseconds
        let elapsedTimeInMilliSec = Double(elapsedTimeInNanoSec) / 1_000_000
        MPLog.mapbox.measure("ViewModels to Features", timeMs: elapsedTimeInMilliSec)

        // Allow cancellation before committing the atomic source update.
        // Partial updates can cause 3D walls/models to disappear.
        try Task.checkCancellation()

        await updateGeoJSONSource(
            features: features,
            geometryFeatures: featuresGeometry,
            nonCollisionFeatures: featuresNonCollision,
            featuresExtrusions: featuresExtrusions,
            featuresWalls: featuresWalls,
            features3DModels: features3DModels
        )
    }

    private func removeInfoWindow(for model: any MPViewModel) async {
        if let infoWindow = infoWindows[model.id] {
            infoWindow.remove()
            infoWindows.removeValue(forKey: model.id)
        }
    }

    private func updateInfoWindow(for model: any MPViewModel) async {
        if model.showInfoWindow {
            if let point = model.marker?.geometry.coordinates as? MPPoint, let location = locationLookup(model.id) {
                await createOrUpdateInfoWindow(for: model, at: point, location: location)
            }
        } else {
            infoWindowDeselected(modelId: model.id)
            if infoWindows[model.id] != nil {
                await removeInfoWindow(for: model)
            }
        }
    }

    /// The location is rendered without its info window, so it is no longer selected: selecting it again is a new
    /// selection, and its info window may take focus again.
    func infoWindowDeselected(modelId: String) {
        if focusedInfoWindowModelId == modelId {
            focusedInfoWindowModelId = nil
        }
    }

    /// Mapbox shows an info window when it has placed it, which can be a frame or more after it was added, or
    /// later still if it was off screen. Focus moves then, once per selection and only if the host allows it.
    func infoWindowBecameVisible(_ infoWindowView: UIView, modelId: String) {
        guard provider?.moveAccessibilityFocusToInfoWindow ?? true,
            modelId != focusedInfoWindowModelId,
            let mapView
        else { return }
        if MPAccessibilityFocus.moveFocus(toInfoWindow: infoWindowView, on: mapView) {
            focusedInfoWindowModelId = modelId
        }
    }

    private func createOrUpdateInfoWindow(for model: any MPViewModel, at point: MPPoint, location: MPLocation) async {
        var yOffset = 0.0
        var xOffset = 0.0

        let respectDistance = 5.0

        // Based on icon placement and size, compute offsets for the info window
        if let icon = model.data[.icon] as? UIImage {
            if let iconPlacement = model.marker?.properties[.markerIconPlacement] as? String {
                yOffset = (icon.size.height / 2) + respectDistance

                switch iconPlacement {
                case "bottom":
                    yOffset = icon.size.height + respectDistance
                case "top":
                    yOffset = respectDistance
                case "left":
                    xOffset = icon.size.width / 2
                case "right":
                    xOffset = -(icon.size.width / 2)
                case "center":
                    fallthrough
                default:
                    break
                }
            }
        }

        // An open window follows its location: a later render may move the marker or change its icon (SPEX-3136).
        // It is updated in place, not rebuilt, so the host is not asked for a new view on every render, and the
        // window keeps its VoiceOver focus. Mapbox ignores a write of an unchanged value.
        if let infoWindow = infoWindows[model.id] {
            infoWindow.annotatedFeature = .geometry(Point(point.coordinate))
            infoWindow.variableAnchors = Self.infoWindowAnchors(offsetX: xOffset, offsetY: yOffset)
            return
        }

        if let infoWindowView = customInfoWindow?.infoWindowFor(location: location) {
            presentInfoWindow(infoWindowView, at: point.coordinate, offsetX: xOffset, offsetY: yOffset, modelId: model.id)
        }
    }

    /// Mapbox will automatically adjust to the "best" anchor, depending on surroundings - but we just want to ensure
    /// it appears above the marker, and thus only provide that option.
    private static func infoWindowAnchors(offsetX: Double, offsetY: Double) -> [ViewAnnotationAnchorConfig] {
        [ViewAnnotationAnchorConfig(anchor: .bottom, offsetX: offsetX, offsetY: offsetY)]
    }

    /// Adds `infoWindowView` to the map above `coordinate`, and takes VoiceOver to it when it becomes visible.
    /// Internal (not `private`) so tests can present one without a loaded solution behind it.
    func presentInfoWindow(
        _ infoWindowView: UIView, at coordinate: CLLocationCoordinate2D, offsetX: Double, offsetY: Double,
        modelId: String
    ) {
        let view = ViewAnnotation(coordinate: coordinate, view: infoWindowView)

        // Ensure it is shown dispite anything else
        view.allowZElevate = true
        view.allowOverlap = true
        view.ignoreCameraPadding = true
        view.allowOverlapWithPuck = true

        view.variableAnchors = Self.infoWindowAnchors(offsetX: offsetX, offsetY: offsetY)

        // Remember the view annotation
        infoWindows[modelId] = view

        // Add the view annotation to the map
        mapView?.viewAnnotations.add(view)
        setupInfoWindowTapRecognizer(infoWindowView: view.view, modelId: modelId)

        // Take VoiceOver to it once Mapbox has actually shown it (SPEX-2065): the view is in the hierarchy from
        // here on but hidden until placed, and hidden again whenever it is off screen.
        view.onVisibilityChanged = { [weak self, weak infoWindowView] visible in
            guard visible, let self, let infoWindowView else { return }
            self.infoWindowBecameVisible(infoWindowView, modelId: modelId)
        }
    }

    /// Maps Mapbox style image IDs to the ObjectIdentifier of the UIImage that was last added,
    /// enabling O(1) change detection without expensive PNG encoding or MD5 hashing.
    private var imagesAdded = [String: ObjectIdentifier]()

    /// Removes a style image Mapbox reports as unused (e.g. icons hidden below their display rule's
    /// `zoomFrom`) and forgets it, so the next render that needs it registers it again.
    func evictUnusedImage(withId id: String) {
        try? map?.removeImage(withId: id)
        imagesAdded.removeValue(forKey: id)
    }

    private func updateImage(for model: any MPViewModel) async {
        guard let id = model.marker?.id else { return }

        if let icon = model.data[.icon] as? UIImage, model.marker?.properties[.hasImage] as? Bool == true {
            let imageIdentity = ObjectIdentifier(icon)
            // Not an early return: the graphic label below must still be checked.
            if imagesAdded[id] != imageIdentity {
                // Never let one bad image abort the render (see update2DModel).
                do {
                    try styleImaging?.registerImage(icon, id: id)
                    imagesAdded[id] = imageIdentity
                } catch let error as StyleError {
                    // Mapbox rejected the asset itself (e.g. "Raster image reference has invalid data size").
                    // The bytes won't improve on retry, so skip and mark handled — logged once, not every render.
                    MPLog.mapbox.error("Skipping invalid marker image \(id): \(error)")
                    imagesAdded[id] = imageIdentity
                } catch {
                    // Unexpected (non-StyleError) failure: don't abort the render, and don't mark handled,
                    // so a transient failure is retried on the next render instead of being suppressed.
                    MPLog.mapbox.error("Unexpected error adding marker image \(id): \(error)")
                }
            }
        } else if imagesAdded.removeValue(forKey: id) != nil {
            // Only images this renderer tracks: this runs every render, and an untracked image is
            // either gone already or unreachable (the layer reads it only while `hasImage` is true).
            try? map?.removeImage(withId: id)
        }

        if let graphicImage = model.data[.graphicLabelImage] as? UIImage,
            let id = model.marker?.properties[.labelGraphicId] as? String,
            let x = model.marker?.properties[.labelGraphicStretchX] as? [[Int]],
            let y = model.marker?.properties[.labelGraphicStretchY] as? [[Int]],
            let content = model.marker?.properties[.labelGraphicContent] as? [Int], content.count == 4
        {
            // Guard like the marker/2D-model paths so a bad graphic label is logged once, not every render.
            let graphicImageIdentity = ObjectIdentifier(graphicImage)
            guard imagesAdded[id] != graphicImageIdentity else { return }
            do {
                try styleImaging?.registerImage(
                    graphicImage,
                    id: id,
                    stretchX: x.compactMap { ImageStretches(first: Float($0[0]), second: Float($0[1])) },
                    stretchY: y.compactMap { ImageStretches(first: Float($0[0]), second: Float($0[1])) },
                    content: ImageContent(left: Float(content[0]), top: Float(content[1]), right: Float(content[2]), bottom: Float(content[3])))
                imagesAdded[id] = graphicImageIdentity
            } catch let error as StyleError {
                // Bad asset (see updateImage marker path): skip and mark handled.
                MPLog.mapbox.error("Skipping invalid graphic label image \(id): \(error)")
                imagesAdded[id] = graphicImageIdentity
            } catch {
                // Unexpected failure: don't abort, don't mark handled (retry next render).
                MPLog.mapbox.error("Unexpected error adding graphic label image \(id): \(error)")
            }
        }
    }

    private func update2DModel(for model: any MPViewModel) async {
        // Registered under the feature's `model2dId` *property* rather than the feature's own id: the
        // property names the shared image, so locations using the same 2D model asset resolve to one atlas
        // entry instead of one each. The layer's `iconImage` reads the same property, so the two agree.
        if let model2D = model.data[.model2D] as? UIImage,
            let id = model.model2D?.properties[.model2dId] as? String,
            is2dModelsEnabled
        {
            let imageIdentity = ObjectIdentifier(model2D)
            guard imagesAdded[id] != imageIdentity else { return }
            // A single malformed 2D-model image (e.g. a backend asset that decoded to an invalid
            // raster size) makes Mapbox's addImage throw a StyleError. That must NOT abort the render —
            // an uncaught throw here drops every feature on the floor and leaves the previous floor's
            // models on screen (the cross-floor "bleed"). Skip just this image; its symbol renders
            // blank while everything else commits.
            do {
                try styleImaging?.registerImage(model2D, id: id)
                imagesAdded[id] = imageIdentity
            } catch let error as StyleError {
                // Bad asset: skip and mark handled so the same bad bytes aren't retried every render;
                // a re-downloaded (valid) image is a new instance with a new identity and will retry.
                MPLog.mapbox.error("Skipping invalid 2D model image \(id): \(error)")
                imagesAdded[id] = imageIdentity
            } catch {
                // Unexpected failure: don't abort, don't mark handled (retry next render).
                MPLog.mapbox.error("Unexpected error adding 2D model image \(id): \(error)")
            }
        }
    }

    var enabled = true

    private func updateGeoJSONSource(features: [Feature], geometryFeatures: [Feature], nonCollisionFeatures: [Feature], featuresExtrusions: [Feature], featuresWalls: [Feature], features3DModels: [Feature]) async {
        // All six GeoJSON sources must be updated atomically — no cancellation
        // checks between them. A partial update (e.g. geometry updated but walls
        // left stale) causes features like 3D walls to disappear during rapid
        // camera movements when the RenderTaskQueue cancels in-flight tasks.
        sourceCommitting?.commitGeoJSON(.featureCollection(FeatureCollection(features: geometryFeatures)).geoJSONObject, toSourceWithId: Constants.SourceIDs.geoJsonGeometrySource)
        sourceCommitting?.commitGeoJSON(.featureCollection(FeatureCollection(features: nonCollisionFeatures)).geoJSONObject, toSourceWithId: Constants.SourceIDs.geoJsonNoCollisionSource)
        sourceCommitting?.commitGeoJSON(.featureCollection(FeatureCollection(features: featuresExtrusions)).geoJSONObject, toSourceWithId: Constants.SourceIDs.geoJsonSourceExtrusions)
        sourceCommitting?.commitGeoJSON(.featureCollection(FeatureCollection(features: featuresWalls)).geoJSONObject, toSourceWithId: Constants.SourceIDs.geoJsonSourceWalls)
        sourceCommitting?.commitGeoJSON(.featureCollection(FeatureCollection(features: features3DModels)).geoJSONObject, toSourceWithId: Constants.SourceIDs.geoJsonSource3dModels)
        sourceCommitting?.commitGeoJSON(.featureCollection(FeatureCollection(features: features)).geoJSONObject, toSourceWithId: Constants.SourceIDs.geoJsonSource)
    }
}

// MARK: Extensions

/// We are extending the view model protocol with implementations for producing Mapbox 'Feature' objects.
extension MPViewModel {
    // Internal rather than fileprivate so the Mapbox test target can assert what actually lands on
    // the feature, matching `model2DFeature` below.
    var markerFeature: Feature? {
        guard let marker else { return nil }

        var feature = Feature(geometry: marker.geometry.featureGeometry())

        feature.identifier = .string(id)
        feature.properties = JSONObject()
        if let hasImage = marker.properties[.hasImage] as? Bool { feature.properties?[Key.hasImage.rawValue] = JSONValue(hasImage) }
        if let markerId = marker.properties[.markerId] as? String { feature.properties?[Key.markerId.rawValue] = JSONValue(markerId) }
        if let markerIconPlacement = marker.properties[.markerIconPlacement] as? String { feature.properties?[Key.markerIconPlacement.rawValue] = JSONValue(markerIconPlacement) }
        if let labelType = (marker.properties[.labelType] as? MPLabelType)?.rawValue { feature.properties?[Key.labelType.rawValue] = JSONValue(labelType) }
        if let markerLabel = marker.properties[.markerLabel] as? String { feature.properties?[Key.markerLabel.rawValue] = JSONValue(markerLabel) }
        if let labelAnchor = marker.properties[.labelAnchor] as? String { feature.properties?[Key.labelAnchor.rawValue] = JSONValue(labelAnchor) }
        if let labelOffset = marker.properties[.labelOffset] as? [Double] {
            feature.properties?[Key.labelOffset.rawValue] = JSONValue(JSONArray(labelOffset.map { JSONValue($0) }))
        }
        if let labelOffsetScaled = marker.properties[.labelOffsetScaled] as? [Double] {
            feature.properties?[Key.labelOffsetScaled.rawValue] = JSONValue(JSONArray(labelOffsetScaled.map { JSONValue($0) }))
        }
        if let markerGeometryArea = marker.properties[.markerGeometryArea] as? Double { feature.properties?[Key.markerGeometryArea.rawValue] = JSONValue(markerGeometryArea) }
        if let markerIconScale = marker.properties[.markerIconScale] as? Double { feature.properties?[Key.markerIconScale.rawValue] = JSONValue(markerIconScale) }
        // Double, not Int: the default rule's UInt.max ("no limit") overflows Int.
        if let labelMaxWidth = marker.properties[.labelMaxWidth] as? UInt { feature.properties?[Key.labelMaxWidth.rawValue] = JSONValue(Double(labelMaxWidth)) }
        if let labelSize = marker.properties[.labelSize] as? Int { feature.properties?[Key.labelSize.rawValue] = JSONValue(labelSize) }
        if let labelColor = marker.properties[.labelColor] as? String { feature.properties?[Key.labelColor.rawValue] = JSONValue(labelColor) }
        if let labelOpacity = marker.properties[.labelOpacity] as? Double { feature.properties?[Key.labelOpacity.rawValue] = JSONValue(labelOpacity) }
        if let labelHaloColor = marker.properties[.labelHaloColor] as? String { feature.properties?[Key.labelHaloColor.rawValue] = JSONValue(labelHaloColor) }
        if let labelHaloWidth = marker.properties[.labelHaloWidth] as? Int { feature.properties?[Key.labelHaloWidth.rawValue] = JSONValue(labelHaloWidth) }
        if let labelHaloBlur = marker.properties[.labelHaloBlur] as? Int { feature.properties?[Key.labelHaloBlur.rawValue] = JSONValue(labelHaloBlur) }
        if let labelBearing = marker.properties[.labelBearing] as? Double { feature.properties?[Key.labelBearing.rawValue] = JSONValue(labelBearing) }
        if let labelGraphicId = marker.properties[.labelGraphicId] as? String { feature.properties?[Key.labelGraphicId.rawValue] = JSONValue(labelGraphicId) }
        if let labelGraphicStretchX = marker.properties[.labelGraphicStretchX] as? [[Int]] {
            feature.properties?[Key.labelGraphicStretchX.rawValue] = JSONValue(JSONArray(labelGraphicStretchX.map { JSONValue(JSONArray($0.map { JSONValue(Int($0)) })) }))
        }
        if let labelGraphicStretchY = marker.properties[.labelGraphicStretchY] as? [[Int]] {
            feature.properties?[Key.labelGraphicStretchY.rawValue] = JSONValue(JSONArray(labelGraphicStretchY.map { JSONValue(JSONArray($0.map { JSONValue($0) })) }))
        }
        if let labelGraphicContent = marker.properties[.labelGraphicContent] as? [Int] {
            feature.properties?[Key.labelGraphicContent.rawValue] = JSONValue(JSONArray(labelGraphicContent.map { JSONValue($0) }))
        }
        if let markerType = (marker.properties[.type] as? MPRenderedFeatureType)?.rawValue { feature.properties?[Key.type.rawValue] = JSONValue(markerType) }
        if let clickable = marker.properties[.clickable] as? Bool { feature.properties?[Key.clickable.rawValue] = JSONValue(clickable) }

        return feature
    }

    var polygonFeature: Feature? {
        guard let polygon else { return nil }

        var feature = Feature(geometry: polygon.geometry.featureGeometry())

        feature.identifier = .string(id)
        feature.properties = JSONObject()
        if let polygonFillcolor = polygon.properties[.polygonFillcolor] as? String { feature.properties?[Key.polygonFillcolor.rawValue] = JSONValue(polygonFillcolor) }
        if let polygonFillOpacity = polygon.properties[.polygonFillOpacity] as? Double { feature.properties?[Key.polygonFillOpacity.rawValue] = JSONValue(polygonFillOpacity) }
        if let polygonStrokeColor = polygon.properties[.polygonStrokeColor] as? String { feature.properties?[Key.polygonStrokeColor.rawValue] = JSONValue(polygonStrokeColor) }
        if let polygonStrokeOpacity = polygon.properties[.polygonStrokeOpacity] as? Double { feature.properties?[Key.polygonStrokeOpacity.rawValue] = JSONValue(polygonStrokeOpacity) }
        if let polygonStrokeWidth = polygon.properties[.polygonStrokeWidth] as? Double { feature.properties?[Key.polygonStrokeWidth.rawValue] = JSONValue(polygonStrokeWidth) }
        // The polygon fill layer uses polygonArea as fillSortKey for z-ordering.
        // Dropped from the perf refactor (bfce0dff7) → smaller rooms could render
        // behind larger building outlines because every polygon got the same null sort key.
        if let polygonArea = polygon.properties[.polygonArea] as? Double { feature.properties?[Key.polygonArea.rawValue] = JSONValue(polygonArea) }
        if let polygonType = (polygon.properties[.type] as? MPRenderedFeatureType)?.rawValue { feature.properties?[Key.type.rawValue] = JSONValue(polygonType) }
        if let clickable = polygon.properties[.clickable] as? Bool { feature.properties?[Key.clickable.rawValue] = JSONValue(clickable) }

        return feature
    }

    var floorPlanFeature: Feature? {
        guard let floorPlan = floorPlanExtrusion else { return nil }

        var feature = Feature(geometry: floorPlan.geometry.featureGeometry())

        feature.identifier = .string(id)
        feature.properties = JSONObject()
        if let floorPlanFillColor = floorPlan.properties[.floorPlanFillColor] as? String { feature.properties?[Key.floorPlanFillColor.rawValue] = JSONValue(floorPlanFillColor) }
        if let floorPlanFillOpacity = floorPlan.properties[.floorPlanFillOpacity] as? Double { feature.properties?[Key.floorPlanFillOpacity.rawValue] = JSONValue(floorPlanFillOpacity) }
        if let floorPlanStrokeColor = floorPlan.properties[.floorPlanStrokeColor] as? String { feature.properties?[Key.floorPlanStrokeColor.rawValue] = JSONValue(floorPlanStrokeColor) }
        if let floorPlanStrokeOpacity = floorPlan.properties[.floorPlanStrokeOpacity] as? Double { feature.properties?[Key.floorPlanStrokeOpacity.rawValue] = JSONValue(floorPlanStrokeOpacity) }
        if let floorPlanStrokeWidth = floorPlan.properties[.floorPlanStrokeWidth] as? Double { feature.properties?[Key.floorPlanStrokeWidth.rawValue] = JSONValue(floorPlanStrokeWidth) }
        if let floorPlanType = (floorPlan.properties[.type] as? MPRenderedFeatureType)?.rawValue { feature.properties?[Key.type.rawValue] = JSONValue(floorPlanType) }
        if let inRange = floorPlan.properties[.floorPlanInRange] as? Bool { feature.properties?[Key.floorPlanInRange.rawValue] = JSONValue(inRange) }
        // In engine zoom, which the floor plan layers' filter compares it with.
        if let zoomFrom = floorPlan.properties[.floorPlanZoomFrom] as? Double {
            feature.properties?[Key.floorPlanZoomFrom.rawValue] = JSONValue(MBRenderer.engineZoom(mapsIndoorsZoom: zoomFrom))
        }

        return feature
    }

    var model2DFeature: Feature? {
        guard let model2D else { return nil }

        // SymbolLayer renders the icon-image at the feature's Point geometry.
        // For a 2D model the producer always emits an MPPoint, so this guard
        // should never trip — `featureGeometry()` only returns nil for
        // unrecognised coordinate types. We bail rather than emitting a
        // geometry-less Feature, which would silently re-introduce the
        // invisible-symbol bug from bfce0dff7.
        guard let geometry = model2D.geometry.featureGeometry() else {
            assertionFailure("2D model feature has unrecognised geometry coordinate type — symbol will not be rendered")
            return nil
        }
        var feature = Feature(geometry: geometry)

        feature.identifier = .string(id)
        feature.properties = JSONObject()
        if let model2dId = model2D.properties[.model2dId] as? String { feature.properties?[Key.model2dId.rawValue] = JSONValue(model2dId) }
        if let model2dBearing = model2D.properties[.model2dBearing] as? Double { feature.properties?[Key.model2dBearing.rawValue] = JSONValue(model2dBearing) }
        if let model2DScale = model2D.properties[.model2DScale] as? Double { feature.properties?[Key.model2DScale.rawValue] = JSONValue(model2DScale) }
        if let model2DIsElevated = model2D.properties[.model2DIsElevated] as? Bool { feature.properties?[Key.model2DIsElevated.rawValue] = JSONValue(model2DIsElevated) }
        if let model2DType = (model2D.properties[.type] as? MPRenderedFeatureType)?.rawValue { feature.properties?[Key.type.rawValue] = JSONValue(model2DType) }
        if let clickable = model2D.properties[.clickable] as? Bool { feature.properties?[Key.clickable.rawValue] = JSONValue(clickable) }

        return feature
    }

    var model2DGeometryFeature: Feature? {
        guard let center = ((model2D?.geometry as? MPViewModelFeatureGeometry)?.coordinates as? MPPoint)?.coordinate,
            let bearing = model2D?.properties[.model2dBearing] as? Double,
            let width = model2D?.properties[.model2DWidth] as? Double,
            let height = model2D?.properties[.model2DHeight] as? Double
        else { return nil }

        let centerToCornerDist = hypot(width, height) / 2

        let a = width / 2
        let b = height / 2
        let c = hypot(a, b)

        let angle = acos((pow(c, 2) + pow(a, 2) - pow(b, 2)) / (2 * c * a)) * (180 / .pi)

        let pointA = center.computeOffset(distanceMeters: centerToCornerDist, heading: (90 - angle) + bearing)
        let pointB = center.computeOffset(distanceMeters: centerToCornerDist, heading: (90 + angle) + bearing)
        let pointC = center.computeOffset(distanceMeters: centerToCornerDist, heading: ((90 - angle) + 180) + bearing)
        let pointD = center.computeOffset(distanceMeters: centerToCornerDist, heading: ((90 + angle) + 180) + bearing)

        let geometry = Polygon([[pointA, pointB, pointC, pointD]])

        var feature = Feature(geometry: geometry)
        feature.identifier = .string(id)

        // For debugging, the model 2D bounding geometry can be rendered as a polygon feature - just increase opacity below
        feature.properties = JSONObject()
        feature.properties?[Key.polygonFillcolor.rawValue] = "#FF0000"
        feature.properties?[Key.polygonFillOpacity.rawValue] = 0.0
        feature.properties?[Key.polygonStrokeOpacity.rawValue] = 0.0
        feature.properties?[Key.polygonArea.rawValue] = JSONValue(width * height)
        feature.properties?[Key.type.rawValue] = JSONValue(MPRenderedFeatureType.model2d.rawValue)

        return feature
    }

    var model3DFeature: Feature? {
        guard let model3D else { return nil }

        var feature = Feature(geometry: model3D.geometry.featureGeometry())

        feature.identifier = .string(id)
        feature.properties = JSONObject()
        if let model3dId = model3D.properties[.model3dId] as? String { feature.properties?[Key.model3dId.rawValue] = JSONValue(model3dId) }
        if let scale = model3D.properties[.model3DScale] as? [Double] {
            feature.properties?[Key.model3DScale.rawValue] = JSONValue(JSONArray(scale.map { JSONValue($0) }))
        }
        if let rotation = model3D.properties[.model3DRotation] as? [Double] {
            feature.properties?[Key.model3DRotation.rawValue] = JSONValue(JSONArray(rotation.map { JSONValue($0) }))
        }
        if let model3DType = (model3D.properties[.type] as? MPRenderedFeatureType)?.rawValue { feature.properties?[Key.type.rawValue] = JSONValue(model3DType) }
        if let clickable = model3D.properties[.clickable] as? Bool { feature.properties?[Key.clickable.rawValue] = JSONValue(clickable) }
        if let inRange = model3D.properties[.model3DInRange] as? Bool { feature.properties?[Key.model3DInRange.rawValue] = JSONValue(inRange) }
        // In engine zoom, which the model layer's filter compares them with.
        if let zoomFrom = model3D.properties[.model3DZoomFrom] as? Double {
            feature.properties?[Key.model3DZoomFrom.rawValue] = JSONValue(MBRenderer.engineZoom(mapsIndoorsZoom: zoomFrom))
        }
        if let zoomTo = model3D.properties[.model3DZoomTo] as? Double {
            feature.properties?[Key.model3DZoomTo.rawValue] = JSONValue(MBRenderer.engineZoom(mapsIndoorsZoom: zoomTo))
        }

        return feature
    }

    var wallExtrusionFeature: Feature? {
        guard let wallExtrusion else { return nil }

        var feature = Feature(geometry: wallExtrusion.geometry.featureGeometry())

        feature.identifier = .string(id)
        feature.properties = JSONObject()
        if let wallExtrusionColor = wallExtrusion.properties[.wallExtrusionColor] as? String { feature.properties?[Key.wallExtrusionColor.rawValue] = JSONValue(wallExtrusionColor) }
        if let wallExtrusionHeight = wallExtrusion.properties[.wallExtrusionHeight] as? Double { feature.properties?[Key.wallExtrusionHeight.rawValue] = JSONValue(wallExtrusionHeight) }
        if let wallExtrusionType = (wallExtrusion.properties[.type] as? MPRenderedFeatureType)?.rawValue { feature.properties?[Key.type.rawValue] = JSONValue(wallExtrusionType) }
        if let clickable = wallExtrusion.properties[.clickable] as? Bool { feature.properties?[Key.clickable.rawValue] = JSONValue(clickable) }

        return feature
    }

    var featureExtrusionFeature: Feature? {
        guard let featureExtrusion else { return nil }

        var feature = Feature(geometry: featureExtrusion.geometry.featureGeometry())

        feature.identifier = .string(id)
        feature.properties = JSONObject()
        if let featureExtrusionColor = featureExtrusion.properties[.featureExtrusionColor] as? String { feature.properties?[Key.featureExtrusionColor.rawValue] = JSONValue(featureExtrusionColor) }
        if let featureExtrusionHeight = featureExtrusion.properties[.featureExtrusionHeight] as? Double { feature.properties?[Key.featureExtrusionHeight.rawValue] = JSONValue(featureExtrusionHeight) }
        if let featureExtrusionType = (featureExtrusion.properties[.type] as? MPRenderedFeatureType)?.rawValue { feature.properties?[Key.type.rawValue] = JSONValue(featureExtrusionType) }
        if let clickable = featureExtrusion.properties[.clickable] as? Bool { feature.properties?[Key.clickable.rawValue] = JSONValue(clickable) }

        return feature
    }
}

extension CLLocationCoordinate2D {
    fileprivate func computeOffset(distanceMeters: Double, heading: Double) -> CLLocationCoordinate2D {
        let earthRadius = 6378137.0
        let distance = distanceMeters / earthRadius
        let heading = heading.radians
        let fromLat = latitude.radians
        let fromLng = longitude.radians
        let cosDistance = cos(distance)
        let sinDistance = sin(distance)
        let sinFromLat = sin(fromLat)
        let cosFromLat = cos(fromLat)
        let sinLat = cosDistance * sinFromLat + sinDistance * cosFromLat * cos(heading)
        let dLng = atan2(sinDistance * cosFromLat * sin(heading), cosDistance - sinFromLat * sinLat)
        return CLLocationCoordinate2D(latitude: asin(sinLat).degrees, longitude: (fromLng + dLng).degrees)
    }
}

private class UnfairLock {
    // https://swiftrocks.com/thread-safety-in-swift

    private var _lock: UnsafeMutablePointer<os_unfair_lock>

    init() {
        _lock = UnsafeMutablePointer<os_unfair_lock>.allocate(capacity: 1)
        _lock.initialize(to: os_unfair_lock())
    }

    deinit {
        _lock.deallocate()
    }

    func locked<ReturnValue>(_ f: () throws -> ReturnValue) rethrows -> ReturnValue {
        os_unfair_lock_lock(_lock)
        defer { os_unfair_lock_unlock(_lock) }
        return try f()
    }
}

// MARK: Temporarily here

/// The different positions to place label of an MPLocation on the map.
@objc enum MPLabelPosition: Int, Codable {
    /// Will place labels on top.
    case top

    /// Will place labels on bottom.
    case bottom

    /// Will place labels on left.
    case left

    /// Will place labels on right.
    case right
}

extension LRUCache<String, ([Feature], [Feature], [Feature], [Feature], [Feature], [Feature])> {
    fileprivate subscript(key: String) -> ([Feature], [Feature], [Feature], [Feature], [Feature], [Feature])? {
        get {
            value(forKey: key)
        }
        set {
            if let array = newValue {
                let stride = MemoryLayout<Feature>.stride
                let usedBytes = array.0.count * stride + array.1.count * stride + array.2.count * stride + array.3.count * stride + array.4.count * stride + array.5.count * stride

                setValue(array, forKey: key, cost: usedBytes)
            } else {
                removeValue(forKey: key)
            }
        }
    }
}

extension MPPolygonGeometry {
    func toPolygon() -> Polygon {
        let coordinates: [[CLLocationCoordinate2D]] = self.coordinates.map {
            $0.map {
                CLLocationCoordinate2D(latitude: $0.latitude, longitude: $0.longitude)
            }
        }
        return Polygon(coordinates)
    }
}

extension [[MPPoint]] {
    func toPolygon() -> Polygon {
        let coordinates: [[CLLocationCoordinate2D]] = self.map {
            $0.map {
                CLLocationCoordinate2D(latitude: $0.latitude, longitude: $0.longitude)
            }
        }
        return Polygon(coordinates)
    }
}

extension MPMultiPolygonGeometry {
    func toMultiPolygon() -> MultiPolygon {
        let coordinates: [[[CLLocationCoordinate2D]]] = self.coordinates.map {
            $0.coordinates.map {
                $0.map {
                    CLLocationCoordinate2D(latitude: $0.latitude, longitude: $0.longitude)
                }
            }
        }
        return MultiPolygon(coordinates)
    }
}

extension [MPPolygonGeometry] {
    func toMultiPolygon() -> MultiPolygon {
        let polygons: [Polygon] = self.map {
            $0.toPolygon()
        }
        return MultiPolygon(polygons)
    }
}

extension [[[MPPoint]]] {
    func toMultiPolygon() -> MultiPolygon {
        let coordinates: [[[CLLocationCoordinate2D]]] = self.map {
            $0.map {
                $0.map {
                    CLLocationCoordinate2D(latitude: $0.latitude, longitude: $0.longitude)
                }
            }
        }
        return MultiPolygon(coordinates)
    }
}

extension MPViewModelFeatureGeometry {
    func featureGeometry() -> GeometryConvertible? {
        switch coordinates {
        case is MPPoint:
            Point((coordinates as! MPPoint).coordinate)
        case is [[MPPoint]]:
            (coordinates as! [[MPPoint]]).toPolygon()
        case is MPPolygonGeometry:
            (coordinates as! MPPolygonGeometry).toPolygon()
        case is [[[MPPoint]]]:
            (coordinates as! [[[MPPoint]]]).toMultiPolygon()
        case is [MPPolygonGeometry]:
            (coordinates as! [MPPolygonGeometry]).toMultiPolygon()
        case is MPMultiPolygonGeometry:
            (coordinates as! MPMultiPolygonGeometry).toMultiPolygon()
        default:
            nil
        }
    }
}
