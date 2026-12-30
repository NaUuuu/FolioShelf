import PDFKit
import SwiftUI

struct PDFBookReaderView: UIViewRepresentable {
    let url: URL
    let initialPageIndex: Int
    let theme: ReaderTheme
    let pageTurnStyle: PageTurnStyle
    @Binding var targetPageIndex: Int?
    var onPageChanged: (Int, Int) -> Void
    var onToggleHUD: () -> Void
    var onReachedEnd: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeUIView(context: Context) -> PDFView {
        let pdfView = PDFView()
        pdfView.autoScales = true
        pdfView.displayDirection = (pageTurnStyle == .scroll) ? .vertical : .horizontal
        pdfView.displayMode = (pageTurnStyle == .scroll) ? .singlePageContinuous : .singlePage
        pdfView.usePageViewController(pageTurnStyle != .scroll, withViewOptions: nil)
        pdfView.backgroundColor = UIColor(theme.backgroundColor)

        if let doc = PDFDocument(url: url) {
            pdfView.document = doc
            let clamped = min(max(0, initialPageIndex), max(0, doc.pageCount - 1))
            if let page = doc.page(at: clamped) {
                pdfView.go(to: page)
            }
            DispatchQueue.main.async {
                onPageChanged(clamped, max(1, doc.pageCount))
            }
        }

        NotificationCenter.default.addObserver(
            context.coordinator,
            selector: #selector(Coordinator.handlePageChange(_:)),
            name: .PDFViewPageChanged,
            object: pdfView
        )

        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleTap(_:)))
        tap.cancelsTouchesInView = false
        pdfView.addGestureRecognizer(tap)
        context.coordinator.pdfView = pdfView
        return pdfView
    }

    func updateUIView(_ pdfView: PDFView, context: Context) {
        pdfView.backgroundColor = UIColor(theme.backgroundColor)
        if context.coordinator.lastPageTurnStyle != pageTurnStyle {
            context.coordinator.lastPageTurnStyle = pageTurnStyle
            pdfView.displayDirection = (pageTurnStyle == .scroll) ? .vertical : .horizontal
            pdfView.displayMode = (pageTurnStyle == .scroll) ? .singlePageContinuous : .singlePage
            pdfView.usePageViewController(pageTurnStyle != .scroll, withViewOptions: nil)
        }
        if let target = targetPageIndex, let doc = pdfView.document {
            let clamped = min(max(0, target), max(0, doc.pageCount - 1))
            if let page = doc.page(at: clamped) {
                pdfView.go(to: page)
            }
            DispatchQueue.main.async {
                self.targetPageIndex = nil
            }
        }
    }

    final class Coordinator: NSObject {
        let parent: PDFBookReaderView
        weak var pdfView: PDFView?
        var lastPageTurnStyle: PageTurnStyle

        init(_ parent: PDFBookReaderView) {
            self.parent = parent
            self.lastPageTurnStyle = parent.pageTurnStyle
        }

        deinit {
            NotificationCenter.default.removeObserver(self)
        }

        @objc func handlePageChange(_ notification: Notification) {
            guard let pdfView = notification.object as? PDFView,
                  let doc = pdfView.document,
                  let current = pdfView.currentPage else { return }
            let idx = doc.index(for: current)
            DispatchQueue.main.async {
                self.parent.onPageChanged(idx, max(1, doc.pageCount))
            }
        }

        @objc func handleTap(_ gesture: UITapGestureRecognizer) {
            guard let view = pdfView, let doc = view.document else { return }
            let x = gesture.location(in: view).x
            let ratio = x / max(1, view.bounds.width)
            if ratio > 0.78 {
                if let current = view.currentPage, doc.index(for: current) >= doc.pageCount - 1 {
                    parent.onReachedEnd()
                } else {
                    view.goToNextPage(nil)
                }
            } else if ratio < 0.22 {
                view.goToPreviousPage(nil)
            } else {
                parent.onToggleHUD()
            }
        }
    }
}
