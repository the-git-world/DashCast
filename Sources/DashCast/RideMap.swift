// DashCast — the map on the phone. Press and hold it to choose a place. Without internet it shows the downloaded map.
// AGPL-3.0: see NOTICE.

import MapKit
import SwiftUI

struct RideMap: UIViewRepresentable {
    let route: PlannedRoute?
    let others: [PlannedRoute]
    let stops: [MKMapItem]
    let destination: MKMapItem?
    let parked: CLLocationCoordinate2D?
    let downloaded: Bool
    /// Width of the controls on the left of a wide screen; 0 when they are above and below.
    let column: CGFloat
    let onHold: (CLLocationCoordinate2D) -> Void

    final class Pin: MKPointAnnotation { var kind = Kind.end }
    enum Kind { case bike, stop, end }

    /// The downloaded map in place of Apple's.
    final class Tiles: MKTileOverlay {
        private let store = TileStore()
        private let dark: Bool
        init(dark: Bool) {
            self.dark = dark
            super.init(urlTemplate: nil)
            canReplaceMapContent = true
            minimumZ = 11
            maximumZ = 19
        }
        override func loadTile(at path: MKTileOverlayPath) async throws -> Data {
            store.offline(TileID(z: path.z, x: path.x, y: path.y), dark: dark, scale: 2)?.pngData() ?? Self.empty[dark ? 1 : 0]
        }
        private static let empty: [Data] = [UIColor(white: 0.93, alpha: 1), UIColor(white: 0.13, alpha: 1)].map { c in
            UIGraphicsImageRenderer(size: CGSize(width: 8, height: 8)).pngData { c.setFill(); $0.fill(CGRect(x: 0, y: 0, width: 8, height: 8)) }
        }
    }

    final class Coordinator: NSObject, MKMapViewDelegate {
        var parent: RideMap
        var shown: UUID?
        var line: MKPolyline?
        var otherLines: [MKPolyline] = []
        var tiles: Tiles?
        var tilesKey = ""
        var pins: [Pin] = []
        private var centred = false
        var column: CGFloat = 0
        init(_ p: RideMap) { parent = p }

        @objc func hold(_ g: UILongPressGestureRecognizer) {
            guard g.state == .began, let map = g.view as? MKMapView else { return }
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            parent.onHold(map.convert(g.location(in: map), toCoordinateFrom: map))
        }

        func mapView(_ map: MKMapView, didUpdate user: MKUserLocation) {
            guard !centred, let c = user.location?.coordinate else { return }
            centred = true
            if parent.route == nil { centre(map, c) }
        }

        private func centre(_ map: MKMapView, _ c: CLLocationCoordinate2D) {
            guard column > 0 else { map.setRegion(MKCoordinateRegion(center: c, latitudinalMeters: 2_500, longitudinalMeters: 2_500), animated: false); return }
            let p = MKMapPoint(c), r = 1_250 * MKMapPointsPerMeterAtLatitude(c.latitude)
            map.setVisibleMapRect(MKMapRect(x: p.x - r, y: p.y - r, width: 2 * r, height: 2 * r), edgePadding: UIEdgeInsets(top: 20, left: column, bottom: 20, right: 20), animated: false)
        }

        /// The whole route and the pin (Apple may end the route at an entrance some way from it), clear of the controls.
        func showRoute(_ map: MKMapView) {
            guard let line else { return }
            let clear = column > 0 ? UIEdgeInsets(top: 50, left: column + 40, bottom: 50, right: map.safeAreaInsets.right + 40)
                : UIEdgeInsets(top: 120, left: 40, bottom: map.bounds.height * 0.52, right: 40)
            var all = line.boundingMapRect
            if let d = parent.destination { all = all.union(MKMapRect(origin: MKMapPoint(d.placemark.coordinate), size: MKMapSize(width: 1, height: 1))) }
            map.setVisibleMapRect(all, edgePadding: clear, animated: true)
        }

        /// The phone was opened, closed or turned: once the map has its new size, show the same thing again.
        func refit(_ map: MKMapView) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                guard let self else { return }
                if self.line != nil { self.showRoute(map) } else if self.centred, let c = map.userLocation.location?.coordinate { self.centre(map, c) }
            }
        }

        func mapView(_ map: MKMapView, rendererFor overlay: MKOverlay) -> MKOverlayRenderer {
            if let t = overlay as? MKTileOverlay { return MKTileOverlayRenderer(tileOverlay: t) }
            let r = MKPolylineRenderer(overlay: overlay)
            r.strokeColor = overlay === line ? .systemBlue : .systemGray
            r.lineWidth = 6
            r.lineCap = .round
            r.lineJoin = .round
            return r
        }

        func mapView(_ map: MKMapView, viewFor annotation: MKAnnotation) -> MKAnnotationView? {
            guard let pin = annotation as? Pin else { return nil }
            let v = MKMarkerAnnotationView(annotation: pin, reuseIdentifier: nil)
            v.markerTintColor = pin.kind == .bike ? .systemGreen : pin.kind == .stop ? .systemBlue : .systemOrange
            v.glyphImage = UIImage(systemName: pin.kind == .bike ? "motorcycle.fill" : "mappin")
            v.displayPriority = .required
            return v
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> MKMapView {
        let map = MKMapView()
        map.delegate = context.coordinator
        map.showsUserLocation = true
        let hold = UILongPressGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.hold))
        hold.minimumPressDuration = 0.45
        map.addGestureRecognizer(hold)
        return map
    }

    func updateUIView(_ map: MKMapView, context: Context) {
        let c = context.coordinator
        c.parent = self
        if c.column != column { c.column = column; c.refit(map) }

        let dark = context.environment.colorScheme == .dark
        let key = downloaded ? "\(dark)\(OfflineTiles.shared.version)" : ""
        if key != c.tilesKey {
            c.tilesKey = key
            if let t = c.tiles { map.removeOverlay(t) }
            c.tiles = downloaded ? Tiles(dark: dark) : nil
            if let t = c.tiles { map.insertOverlay(t, at: 0, level: .aboveLabels) }
        }

        if route?.id != c.shown {
            c.shown = route?.id
            if let l = c.line { map.removeOverlay(l) }
            map.removeOverlays(c.otherLines)
            c.otherLines = others.map(\.polyline)
            c.line = route?.polyline
            map.addOverlays(c.otherLines, level: .aboveLabels)
            if let l = c.line {
                map.addOverlay(l, level: .aboveLabels)
                c.showRoute(map)
            }
        }

        if others.isEmpty, !c.otherLines.isEmpty { map.removeOverlays(c.otherLines); c.otherLines = [] } // the ride has started

        var wanted: [(String, CLLocationCoordinate2D, Kind)] = []
        if let parked { wanted.append(("My bike", parked, .bike)) }
        for s in stops { wanted.append((s.name ?? "Stop", s.placemark.coordinate, .stop)) }
        if let d = destination { wanted.append((d.name ?? "Destination", d.placemark.coordinate, .end)) }
        let same = wanted.count == c.pins.count && zip(wanted, c.pins).allSatisfy {
            $0.0 == $1.title && $0.1.latitude == $1.coordinate.latitude && $0.1.longitude == $1.coordinate.longitude && $0.2 == $1.kind
        }
        if !same {
            map.removeAnnotations(c.pins)
            c.pins = wanted.map { let p = Pin(); p.title = $0.0; p.coordinate = $0.1; p.kind = $0.2; return p }
            map.addAnnotations(c.pins)
        }
    }
}
