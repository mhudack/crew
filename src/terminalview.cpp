#include "terminalview.h"

#include "host.h"
#include "wire.h"

#include <QBuffer>
#include <QClipboard>
#include <QDragEnterEvent>
#include <QDropEvent>
#include <QFile>
#include <QFileInfo>
#include <QFontDatabase>
#include <QFontMetricsF>
#include <QGuiApplication>
#include <QImage>
#include <QInputMethodEvent>
#include <QKeyEvent>
#include <QMimeData>
#include <QPainter>
#include <QQuickWindow>
#include <QSGNode>
#include <QSGSimpleRectNode>
#include <QSGSimpleTextureNode>
#include <QSGTexture>
#include <QUrl>
#include <QWheelEvent>

#include <algorithm>
#include <cmath>
#include <memory>
#include <unordered_map>
#include <vector>

namespace {

// The key that makes control codes. On macOS Qt calls Cmd "Control" and the
// real Ctrl key "Meta": Cmd is the app's (its shortcuts), Ctrl the agent's.
#ifdef Q_OS_MACOS
constexpr Qt::KeyboardModifier controlKey = Qt::MetaModifier;
constexpr Qt::KeyboardModifier appKey = Qt::ControlModifier;
#else
constexpr Qt::KeyboardModifier controlKey = Qt::ControlModifier;
constexpr Qt::KeyboardModifier appKey = Qt::NoModifier;
#endif

VTermModifier modifiers(Qt::KeyboardModifiers mods) {
    int result = VTERM_MOD_NONE;
    if (mods & Qt::ShiftModifier)
        result |= VTERM_MOD_SHIFT;
    if (mods & Qt::AltModifier)
        result |= VTERM_MOD_ALT;
    if (mods & controlKey)
        result |= VTERM_MOD_CTRL;
    return VTermModifier(result);
}

// Alt and a printable key is Esc and the key, as terminals send it. On macOS
// Option types a different character instead (Option-e, e is é), which
// arrives already composed, so it goes through as typed.
#ifdef Q_OS_MACOS
constexpr bool altPrefixesText = false;
#else
constexpr bool altPrefixesText = true;
#endif

bool continuation(const VTermScreenCell &cell) { return cell.chars[0] == uint32_t(-1); }

bool isMediaExtension(const QString &ext) {
    const QString e = ext.toLower();
    return e == QLatin1String("png") || e == QLatin1String("jpg") || e == QLatin1String("jpeg")
        || e == QLatin1String("webp") || e == QLatin1String("gif")
        || e == QLatin1String("mp4") || e == QLatin1String("mov")
        || e == QLatin1String("webm") || e == QLatin1String("m4v")
        || e == QLatin1String("mkv");
}

QString quotePathIfNeeded(const QString &path) {
    for (const QChar c : path) {
        if (c.isSpace() || c == QLatin1Char('\'') || c == QLatin1Char('"') || c == QLatin1Char('\\')) {
            QString escaped = path;
            escaped.replace(QLatin1Char('\''), QStringLiteral("'\\''"));
            return QLatin1Char('\'') + escaped + QLatin1Char('\'');
        }
    }
    return path;
}

bool extractImageBytes(const QMimeData *mime, QByteArray *bytes, QString *ext) {
    if (!mime)
        return false;
    struct Format {
        const char *mimeType;
        const char *ext;
    };
    static constexpr Format formats[] = {
        {"image/png", "png"},
        {"image/jpeg", "jpg"},
        {"image/webp", "webp"},
        {"image/gif", "gif"},
    };
    for (const Format &f : formats) {
        if (mime->hasFormat(QLatin1String(f.mimeType))) {
            const QByteArray raw = mime->data(QLatin1String(f.mimeType));
            if (!raw.isEmpty()) {
                *bytes = raw;
                *ext = QLatin1String(f.ext);
                return true;
            }
        }
    }
    if (mime->hasImage()) {
        const QImage img = qvariant_cast<QImage>(mime->imageData());
        if (!img.isNull()) {
            QByteArray encoded;
            QBuffer buf(&encoded);
            buf.open(QIODevice::WriteOnly);
            if (img.save(&buf, "PNG") && !encoded.isEmpty()) {
                *bytes = encoded;
                *ext = QStringLiteral("png");
                return true;
            }
        }
    }
    return false;
}

QStringList localMediaFiles(const QMimeData *mime) {
    if (!mime || !mime->hasUrls())
        return {};
    const QList<QUrl> urls = mime->urls();
    if (urls.isEmpty())
        return {};
    QStringList paths;
    for (const QUrl &url : urls) {
        if (!url.isLocalFile())
            return {};
        const QFileInfo info(url.toLocalFile());
        if (!info.isFile() || !isMediaExtension(info.suffix()))
            return {};
        paths << info.absoluteFilePath();
    }
    return paths;
}

struct RowKey {
    quint64 h1 = 0;
    quint64 h2 = 0;
    bool operator==(const RowKey &o) const { return h1 == o.h1 && h2 == o.h2; }
};

struct RowKeyHash {
    size_t operator()(const RowKey &k) const noexcept {
        return size_t(k.h1 ^ (k.h2 * 0x9e3779b97f4a7c15ULL));
    }
};

inline void mixHash(quint64 &h1, quint64 &h2, quint64 v) {
    h1 ^= v;
    h1 *= 1099511628211ULL;
    h2 ^= v + 0x9e3779b97f4a7c15ULL + (h2 << 6) + (h2 >> 2);
}

struct CursorKey {
    quint64 styleKey = 0;
    uint32_t glyph = 0;
    QRgb cursorRgba = 0;
    QRgb bgRgba = 0;
    bool focused = false;
    bool operator==(const CursorKey &o) const {
        return styleKey == o.styleKey && glyph == o.glyph && cursorRgba == o.cursorRgba
            && bgRgba == o.bgRgba && focused == o.focused;
    }
};

// GPU Scene Graph node for TerminalView: a solid background rect, a pool of
// per-row QSGSimpleTextureNodes backed by an LRU texture cache (so scrolling
// only moves quads on the GPU and rasterizes newly revealed rows), and a tiny
// 1-cell cursor overlay node so cursor motion never dirties row textures.
class TerminalSceneNode : public QSGNode {
public:
    static constexpr int maxCachedRows = 256;

    struct CachedRow {
        std::unique_ptr<QSGTexture> texture;
        quint64 lastUsedFrame = 0;
    };

    TerminalSceneNode() {
        background = new QSGSimpleRectNode();
        appendChildNode(background);

        rowsParent = new QSGNode();
        appendChildNode(rowsParent);
    }

    ~TerminalSceneNode() override {
        // Ensure child texture nodes are destroyed before the textures they
        // reference in rowCache / cursorTexture.
        removeAllChildNodes();
        delete background;
        delete rowsParent;
        delete cursorNode;
    }

    void clearRowCache() {
        // Detach active row nodes before destroying cached textures.
        for (QSGSimpleTextureNode *node : rowNodes) {
            rowsParent->removeChildNode(node);
            delete node;
        }
        rowNodes.clear();
        rowCache.clear();
        clearCursor();
    }

    void clearCursor() {
        if (cursorNode) {
            if (cursorAttached) {
                removeChildNode(cursorNode);
                cursorAttached = false;
            }
            delete cursorNode;
            cursorNode = nullptr;
        }
        cursorTexture.reset();
        hasCursorKey = false;
    }

    void hideCursor() {
        if (cursorNode && cursorAttached) {
            removeChildNode(cursorNode);
            cursorAttached = false;
        }
    }

    void trimRowNodes(size_t usedCount) {
        while (rowNodes.size() > usedCount) {
            QSGSimpleTextureNode *node = rowNodes.back();
            rowNodes.pop_back();
            rowsParent->removeChildNode(node);
            delete node;
        }
    }

    void evictIfNeeded(quint64 currentFrame) {
        if (int(rowCache.size()) <= maxCachedRows)
            return;
        std::vector<std::pair<quint64, RowKey>> candidates;
        candidates.reserve(rowCache.size());
        for (const auto &entry : rowCache) {
            if (entry.second.lastUsedFrame != currentFrame)
                candidates.emplace_back(entry.second.lastUsedFrame, entry.first);
        }
        if (candidates.empty())
            return;
        const size_t targetEvict = rowCache.size() - size_t(maxCachedRows);
        const size_t count = qMin(targetEvict, candidates.size());
        std::nth_element(candidates.begin(), candidates.begin() + ptrdiff_t(count), candidates.end(),
                         [](const auto &a, const auto &b) { return a.first < b.first; });
        for (size_t i = 0; i < count; ++i)
            rowCache.erase(candidates[i].second);
    }

    QSGSimpleRectNode *background = nullptr;
    QSGNode *rowsParent = nullptr;
    std::vector<QSGSimpleTextureNode *> rowNodes;
    std::unordered_map<RowKey, CachedRow, RowKeyHash> rowCache;
    quint64 cachedStyleKey = 0;
    quint64 frameCounter = 0;

    QSGSimpleTextureNode *cursorNode = nullptr;
    std::unique_ptr<QSGTexture> cursorTexture;
    CursorKey cursorKey;
    bool hasCursorKey = false;
    bool cursorAttached = false;
};

} // namespace

TerminalView::TerminalView(QQuickItem *parent) : QQuickItem(parent) {
    setFlag(ItemHasContents, true);
    setFlag(ItemAcceptsInputMethod, true);
    setFlag(ItemAcceptsDrops, true);
    setFlag(ItemIsFocusScope, false);
    setClip(true);
    setAcceptedMouseButtons(Qt::LeftButton | Qt::MiddleButton | Qt::RightButton);
    setActiveFocusOnTab(false);
    // The system's fixed-width font until the theme names one: monospace's
    // on Linux, Menlo or SF Mono on macOS, which knows no "monospace".
    m_font = QFontDatabase::systemFont(QFontDatabase::FixedFont);
    m_font.setStyleHint(QFont::Monospace);
    m_font.setFixedPitch(true);
    m_font.setPixelSize(14);
    measure();

    m_smoothTimer.setInterval(8); // ~120 Hz for silky easing and kinetic inertia.
    connect(&m_smoothTimer, &QTimer::timeout, this, &TerminalView::stepSmoothScroll);
}

void TerminalView::setSession(QObject *object) {
    auto *session = qobject_cast<Session *>(object);
    if (session == m_session)
        return;
    if (m_session) {
        m_session->setVisible(false);
        disconnect(m_session, nullptr, this, nullptr);
    }
    m_session = session;
    stopSmoothScroll();
    m_scrollPixels = 0.0;
    m_wheelRemainder = 0.0;
    m_gestureActive = false;
    m_gestureVelocity = 0.0;
    m_lastVisualVelocity = 0.0;
    m_lastWheelClock.invalidate();
    m_hasSelection = m_selecting = false;
    if (m_session) {
        m_session->setVisible(true);
        connect(m_session, &Session::damaged, this, [this] { update(); });
        connect(m_session, &Session::stateChanged, this, [this] { update(); });
        connect(m_session, &Session::scrollbackChanged, this, [this](int delta) {
            // Someone reading back through the scrollback keeps their exact
            // place while the agent writes underneath.
            if (delta == 0) {
                stopSmoothScroll();
                setScrollPixels(0.0);
            } else if (m_scrollPixels > 0.0 || m_smoothActive || (m_inertiaActive && !m_inertiaForTui)) {
                const qreal shift = delta * m_cellHeight;
                if (m_smoothActive)
                    m_targetScrollPixels = qBound(0.0, m_targetScrollPixels + shift, maxScrollPixels());
                setScrollPixels(m_scrollPixels + shift);
            }
            emit scrollMetricsChanged();
        });
        relayout();
    }
    emit scrollMetricsChanged();
    emit scrollOffsetChanged();
    emit selectionChanged();
    emit sessionChanged();
    update();
}

void TerminalView::setFontFamily(const QString &family) {
    if (family.isEmpty() || family == m_font.family())
        return;
    const qreal oldCellHeight = m_cellHeight;
    m_font.setFamily(family);
    measure();
    ++m_renderStyleVersion;
    if (oldCellHeight > 0.0 && m_scrollPixels > 0.0)
        m_scrollPixels = qBound(0.0, (m_scrollPixels / oldCellHeight) * m_cellHeight, maxScrollPixels());
    relayout();
    emit fontChanged();
    emit scrollMetricsChanged();
    emit scrollOffsetChanged();
}

void TerminalView::setFontSize(int size) {
    size = qBound(8, size, 40);
    if (size == m_font.pixelSize())
        return;
    const qreal oldCellHeight = m_cellHeight;
    m_font.setPixelSize(size);
    measure();
    ++m_renderStyleVersion;
    if (oldCellHeight > 0.0 && m_scrollPixels > 0.0)
        m_scrollPixels = qBound(0.0, (m_scrollPixels / oldCellHeight) * m_cellHeight, maxScrollPixels());
    relayout();
    emit fontChanged();
    emit scrollMetricsChanged();
    emit scrollOffsetChanged();
}

void TerminalView::setScrollSpeed(qreal speed) {
    speed = qBound(0.25, speed, 5.0);
    if (qFuzzyCompare(speed, m_scrollSpeed))
        return;
    m_scrollSpeed = speed;
    emit scrollSpeedChanged();
}

void TerminalView::setForeground(const QColor &color) {
    m_foreground = color;
    ++m_renderStyleVersion;
    emit colorsChanged();
    update();
}

void TerminalView::setBackground(const QColor &color) {
    m_background = color;
    ++m_renderStyleVersion;
    emit colorsChanged();
    update();
}

void TerminalView::setCursorColor(const QColor &color) {
    m_cursorColor = color;
    ++m_renderStyleVersion;
    emit colorsChanged();
    update();
}

void TerminalView::setSelectionColor(const QColor &color) {
    m_selectionColor = color;
    ++m_renderStyleVersion;
    emit colorsChanged();
    update();
}

QVariantList TerminalView::ansiColors() const {
    QVariantList list;
    for (const QColor &color : m_palette)
        list << color;
    return list;
}

void TerminalView::setAnsiColors(const QVariantList &colors) {
    m_palette.clear();
    for (const QVariant &value : colors)
        m_palette << value.value<QColor>();
    ++m_renderStyleVersion;
    emit colorsChanged();
    update();
}

void TerminalView::measure() {
    const QFontMetricsF metrics(m_font);
    m_cellWidth = metrics.horizontalAdvance(QLatin1Char('M'));
    m_cellHeight = qMax<qreal>(1.0, std::ceil(metrics.height()));
    m_ascent = metrics.ascent();

    m_fontBold = m_font;
    m_fontBold.setBold(true);
    m_fontItalic = m_font;
    m_fontItalic.setItalic(true);
    m_fontBoldItalic = m_font;
    m_fontBoldItalic.setBold(true);
    m_fontBoldItalic.setItalic(true);
}

void TerminalView::relayout() {
    const int cols = qMax(10, int(width() / m_cellWidth));
    const int rows = qMax(2, int(height() / m_cellHeight));
    if (cols != m_cols || rows != m_rows) {
        m_cols = cols;
        m_rows = rows;
        emit gridChanged();
        emit scrollMetricsChanged();
    }
    // Nothing is started until the view has a real size, or the agent would
    // draw its first screen for a terminal that is about to change shape.
    if (m_session && width() > 0 && height() > 0)
        m_session->attach(m_rows, m_cols);
    update();
}

void TerminalView::geometryChange(const QRectF &newGeometry, const QRectF &oldGeometry) {
    QQuickItem::geometryChange(newGeometry, oldGeometry);
    if (newGeometry.size() != oldGeometry.size())
        relayout();
}

QColor TerminalView::colorOf(const VTermColor &color, bool foreground) const {
    if (foreground && VTERM_COLOR_IS_DEFAULT_FG(&color))
        return m_foreground;
    if (!foreground && VTERM_COLOR_IS_DEFAULT_BG(&color))
        return m_background;
    if (VTERM_COLOR_IS_RGB(&color))
        return QColor(color.rgb.red, color.rgb.green, color.rgb.blue);
    if (VTERM_COLOR_IS_INDEXED(&color) && color.indexed.idx < m_palette.size())
        return m_palette[color.indexed.idx];
    return m_session->toRgb(color);
}

bool TerminalView::selected(int line, int col) const {
    if (!m_selecting && !m_hasSelection)
        return false;
    Cell from = m_anchor, to = m_head;
    if (to.line < from.line || (to.line == from.line && to.col < from.col))
        std::swap(from, to);
    if (line < from.line || line > to.line)
        return false;
    if (line == from.line && col < from.col)
        return false;
    if (line == to.line && col > to.col)
        return false;
    return true;
}

void TerminalView::selectionSpan(int line, int cols, int *startCol, int *endCol) const {
    *startCol = -1;
    *endCol = -1;
    if (!m_selecting && !m_hasSelection)
        return;
    Cell from = m_anchor, to = m_head;
    if (to.line < from.line || (to.line == from.line && to.col < from.col))
        std::swap(from, to);
    if (line < from.line || line > to.line)
        return;
    *startCol = line == from.line ? qBound(0, from.col, cols - 1) : 0;
    *endCol = line == to.line ? qBound(0, to.col, cols - 1) : cols - 1;
}

void TerminalView::paintRow(QPainter *painter, int line, qreal y, int cols, bool checkSel) const {
    static const VTermScreenCell blank = wire::blankCell();

    const QVector<VTermScreenCell> *cells = m_session->rowCells(line);
    const int rowSize = cells ? int(cells->size()) : 0;
    const VTermScreenCell *rowData = cells ? cells->constData() : nullptr;

    // Coalesce contiguous background runs so colored blocks paint in a few
    // fillRect calls instead of one per cell.
    int bgStart = -1;
    QColor bgColor;
    auto flushBg = [&](int endCol) {
        if (bgStart >= 0) {
            painter->fillRect(QRectF(bgStart * m_cellWidth, y, (endCol - bgStart) * m_cellWidth, m_cellHeight),
                              bgColor);
            bgStart = -1;
        }
    };

    for (int col = 0; col < cols; ++col) {
        const VTermScreenCell &cell = col < rowSize ? rowData[col] : blank;
        if (continuation(cell))
            continue;
        const int span = qMax(1, int(cell.width));
        QColor background = cell.attrs.reverse ? colorOf(cell.fg, true) : colorOf(cell.bg, false);
        if (checkSel && selected(line, col))
            background = m_selectionColor;
        if (background == m_background) {
            flushBg(col);
            continue;
        }
        if (bgStart < 0) {
            bgStart = col;
            bgColor = background;
        } else if (background != bgColor) {
            flushBg(col);
            bgStart = col;
            bgColor = background;
        }
        if (span > 1) {
            // Wide cell spans `span` columns; advance flush boundary past it.
            col += span - 1;
        }
    }
    flushBg(cols);

    // Text in runs of plain ASCII characters sharing a style.
    QString run;
    int runStart = 0;
    QColor runColor;
    const QFont *runFont = &m_font;
    int runUnderline = 0;
    bool runStrike = false;
    auto flush = [&] {
        if (run.isEmpty())
            return;
        painter->setFont(*runFont);
        painter->setPen(runColor);
        const qreal x = runStart * m_cellWidth;
        painter->drawText(QPointF(x, y + m_ascent), run);
        const qreal w = run.size() * m_cellWidth;
        if (runUnderline)
            painter->fillRect(QRectF(x, y + m_ascent + 2, w, 1), runColor);
        if (runStrike)
            painter->fillRect(QRectF(x, y + m_cellHeight / 2, w, 1), runColor);
        run.clear();
    };

    for (int col = 0; col < cols; ++col) {
        const VTermScreenCell &cell = col < rowSize ? rowData[col] : blank;
        if (continuation(cell) || cell.attrs.conceal) {
            flush();
            continue;
        }
        const uint32_t c = cell.chars[0];
        if (c == 0) {
            flush();
            continue;
        }
        if (c == ' ' && !cell.attrs.underline && !cell.attrs.strike) {
            if (!run.isEmpty() && !runUnderline && !runStrike)
                run += QLatin1Char(' ');
            else
                flush();
            continue;
        }
        const QColor color = cell.attrs.reverse ? colorOf(cell.bg, false) : colorOf(cell.fg, true);
        const QFont *font = cell.attrs.bold && cell.attrs.italic ? &m_fontBoldItalic
                          : cell.attrs.bold                     ? &m_fontBold
                          : cell.attrs.italic                   ? &m_fontItalic
                                                                : &m_font;
        const bool simple = c >= 0x20 && c < 0x7f && cell.chars[1] == 0 && cell.width <= 1;
        if (simple && (run.isEmpty() || (color == runColor && font == runFont
                                         && int(cell.attrs.underline) == runUnderline
                                         && bool(cell.attrs.strike) == runStrike))) {
            if (run.isEmpty()) {
                runStart = col;
                runColor = color;
                runFont = font;
                runUnderline = cell.attrs.underline;
                runStrike = cell.attrs.strike;
            }
            run += QChar(char16_t(c));
            continue;
        }
        flush();
        if (simple) {
            runStart = col;
            runColor = color;
            runFont = font;
            runUnderline = cell.attrs.underline;
            runStrike = cell.attrs.strike;
            run += QChar(char16_t(c));
            continue;
        }
        // Non-ASCII (box drawing, symbols, emoji, combining marks) is
        // placed in its own cell so fallback font advances stay aligned.
        QString text;
        for (int i = 0; i < VTERM_MAX_CHARS_PER_CELL && cell.chars[i]; ++i)
            text += QString::fromUcs4(reinterpret_cast<const char32_t *>(&cell.chars[i]), 1);
        painter->setFont(*font);
        painter->setPen(color);
        painter->drawText(QPointF(col * m_cellWidth, y + m_ascent), text);
        if (cell.attrs.underline)
            painter->fillRect(QRectF(col * m_cellWidth, y + m_ascent + 2, qMax(1, int(cell.width)) * m_cellWidth, 1),
                              color);
    }
    flush();
}

void TerminalView::paint(QPainter *painter) {
    const QRectF bounds(0, 0, width(), height());
    painter->fillRect(bounds, m_background);
    if (!m_session)
        return;

    painter->setClipRect(bounds);

    const int scrollback = m_session->scrollbackLines();
    const int wholeLines = int(std::floor(m_scrollPixels / m_cellHeight));
    const qreal subPixel = m_scrollPixels - wholeLines * m_cellHeight;
    const int top = scrollback - wholeLines;
    const int lastLine = scrollback + m_session->rows();
    const int cols = qMin(m_cols, m_session->cols());
    const bool checkSel = m_selecting || m_hasSelection;

    // When scrolled by a fractional pixel amount, draw one partial line above
    // row 0 and one partial line at the bottom so scrolling glides smoothly.
    const int firstRow = subPixel > 0.0 ? -1 : 0;
    const int lastRow = m_rows;

    for (int row = firstRow; row <= lastRow; ++row) {
        const int line = top + row;
        if (line < 0)
            continue;
        if (line >= lastLine)
            break;
        const qreal y = row * m_cellHeight + subPixel;
        if (y >= height() || y + m_cellHeight <= 0)
            continue;
        paintRow(painter, line, y, cols, checkSel);
    }

    // The cursor, where the agent left it, unless it hid it.
    if (m_scrollPixels < 0.5 && m_session->running() && m_session->cursorVisible()) {
        const VTermPos pos = m_session->cursor();
        const QRectF rect(pos.col * m_cellWidth, pos.row * m_cellHeight + subPixel, m_cellWidth, m_cellHeight);
        if (m_focused) {
            painter->fillRect(rect, m_cursorColor);
            const VTermScreenCell cell = m_session->cell(scrollback + pos.row, pos.col);
            if (cell.chars[0] > 0x20 && !continuation(cell)) {
                painter->setFont(m_font);
                painter->setPen(m_background);
                painter->drawText(QPointF(rect.x(), rect.y() + m_ascent),
                                  QString::fromUcs4(reinterpret_cast<const char32_t *>(&cell.chars[0]), 1));
            }
        } else {
            painter->setPen(m_cursorColor);
            painter->setBrush(Qt::NoBrush);
            painter->drawRect(rect.adjusted(0.5, 0.5, -0.5, -0.5));
        }
    }
}

QSGNode *TerminalView::updatePaintNode(QSGNode *oldNode, UpdatePaintNodeData *) {
    auto *root = static_cast<TerminalSceneNode *>(oldNode);
    QQuickWindow *win = window();
    if (!win || width() <= 0.0 || height() <= 0.0)
        return root;

    if (!root)
        root = new TerminalSceneNode();

    root->background->setRect(QRectF(0.0, 0.0, width(), height()));
    root->background->setColor(m_background);

    if (!m_session) {
        root->trimRowNodes(0);
        root->hideCursor();
        return root;
    }

    const qreal dpr = qMax<qreal>(1.0, win->effectiveDevicePixelRatio());
    const qreal logicalRowW = qMax<qreal>(1.0, std::ceil(width()));
    const int texW = qMax(1, int(std::ceil(logicalRowW * dpr)));
    const int texH = qMax(1, int(std::round(m_cellHeight * dpr)));

    quint64 styleH1 = 14695981039346656037ULL;
    quint64 styleH2 = 0x243f6a8885a308d3ULL;
    mixHash(styleH1, styleH2, m_renderStyleVersion);
    mixHash(styleH1, styleH2, quint64(texW));
    mixHash(styleH1, styleH2, quint64(texH));
    mixHash(styleH1, styleH2, quint64(std::round(dpr * 1000.0)));
    const quint64 styleKey = styleH1 ^ (styleH2 >> 1);
    if (root->cachedStyleKey != styleKey) {
        root->clearRowCache();
        root->cachedStyleKey = styleKey;
    }

    const quint64 frame = ++root->frameCounter;

    const int scrollback = m_session->scrollbackLines();
    const int wholeLines = int(std::floor(m_scrollPixels / m_cellHeight));
    const qreal subPixel = m_scrollPixels - wholeLines * m_cellHeight;
    const int top = scrollback - wholeLines;
    const int lastLine = scrollback + m_session->rows();
    const int cols = qMin(m_cols, m_session->cols());
    const bool checkSel = m_selecting || m_hasSelection;
    const QSGTexture::Filtering filtering = subPixel > 0.01 ? QSGTexture::Linear : QSGTexture::Nearest;

    const int firstRow = subPixel > 0.0 ? -1 : 0;
    const int lastRow = m_rows;

    auto packColor = [&](const VTermColor &c) -> quint32 {
        if (VTERM_COLOR_IS_RGB(&c))
            return 0x10000000u | (quint32(c.rgb.red) << 16) | (quint32(c.rgb.green) << 8) | quint32(c.rgb.blue);
        if (VTERM_COLOR_IS_INDEXED(&c)) {
            if (c.indexed.idx < m_palette.size())
                return 0x20000000u | quint32(c.indexed.idx);
            const QColor rgb = m_session->toRgb(c);
            return 0x30000000u | (rgb.rgb() & 0x00ffffffu);
        }
        return quint32(c.type) << 24;
    };

    size_t usedNodes = 0;

    for (int row = firstRow; row <= lastRow; ++row) {
        const int line = top + row;
        if (line < 0)
            continue;
        if (line >= lastLine)
            break;
        const qreal y = row * m_cellHeight + subPixel;
        if (y >= height() || y + m_cellHeight <= 0.0)
            continue;

        const QVector<VTermScreenCell> *cells = m_session->rowCells(line);
        const int rowSize = cells ? int(cells->size()) : 0;
        const VTermScreenCell *rowData = cells ? cells->constData() : nullptr;

        int selStart = -1;
        int selEnd = -1;
        if (checkSel)
            selectionSpan(line, cols, &selStart, &selEnd);

        bool isBlank = (selStart < 0);
        quint64 h1 = 14695981039346656037ULL;
        quint64 h2 = 0x243f6a8885a308d3ULL;
        mixHash(h1, h2, quint64(cols));
        mixHash(h1, h2, quint64(selStart + 1));
        mixHash(h1, h2, quint64(selEnd + 1));

        const int limit = qMin(cols, rowSize);
        for (int col = 0; col < limit; ++col) {
            const VTermScreenCell &cell = rowData[col];
            const quint32 attrs = quint32(cell.attrs.bold)
                | (quint32(cell.attrs.underline) << 1)
                | (quint32(cell.attrs.italic) << 3)
                | (quint32(cell.attrs.blink) << 4)
                | (quint32(cell.attrs.reverse) << 5)
                | (quint32(cell.attrs.conceal) << 6)
                | (quint32(cell.attrs.strike) << 7)
                | (quint32(cell.attrs.font) << 8)
                | (quint32(cell.width) << 12);

            const bool defaultFg = VTERM_COLOR_IS_DEFAULT_FG(&cell.fg);
            const bool defaultBg = VTERM_COLOR_IS_DEFAULT_BG(&cell.bg);

            // Fast-skip untouched blank cells while keeping the hash exact.
            if (cell.chars[0] == 0 && attrs == (1u << 12) && defaultFg && defaultBg)
                continue;

            if (isBlank) {
                const bool visibleChar = cell.chars[0] != 0
                    && !(cell.chars[0] == ' ' && !cell.attrs.underline && !cell.attrs.strike);
                if (visibleChar || cell.attrs.reverse || !defaultBg)
                    isBlank = false;
            }

            mixHash(h1, h2, (quint64(col) << 32) | quint64(attrs));
            mixHash(h1, h2, (quint64(packColor(cell.fg)) << 32) | quint64(packColor(cell.bg)));
            for (int i = 0; i < VTERM_MAX_CHARS_PER_CELL; ++i) {
                const uint32_t ch = cell.chars[i];
                if (ch == 0)
                    break;
                mixHash(h1, h2, (quint64(i + 1) << 32) | quint64(ch));
            }
        }

        if (isBlank)
            continue;

        const RowKey key{h1, h2};
        auto it = root->rowCache.find(key);
        if (it == root->rowCache.end()) {
            QImage img(texW, texH, QImage::Format_ARGB32_Premultiplied);
            img.setDevicePixelRatio(dpr);
            img.fill(m_background);
            QPainter p(&img);
            paintRow(&p, line, 0.0, cols, checkSel);
            p.end();

            TerminalSceneNode::CachedRow cached;
            cached.texture.reset(win->createTextureFromImage(img, QQuickWindow::TextureIsOpaque));
            cached.lastUsedFrame = frame;
            if (!cached.texture)
                continue;
            it = root->rowCache.emplace(key, std::move(cached)).first;
        } else {
            it->second.lastUsedFrame = frame;
        }

        QSGSimpleTextureNode *node = nullptr;
        bool isNewNode = false;
        if (usedNodes < root->rowNodes.size()) {
            node = root->rowNodes[usedNodes];
        } else {
            node = new QSGSimpleTextureNode();
            node->setOwnsTexture(false);
            root->rowNodes.push_back(node);
            isNewNode = true;
        }
        ++usedNodes;

        node->setTexture(it->second.texture.get());
        node->setFiltering(filtering);
        node->setRect(QRectF(0.0, y, logicalRowW, m_cellHeight));
        if (isNewNode)
            root->rowsParent->appendChildNode(node);
    }

    root->trimRowNodes(usedNodes);
    root->evictIfNeeded(frame);

    // Lightweight 1-cell cursor overlay node so cursor movement never invalidates
    // any cached row texture.
    if (m_scrollPixels < 0.5 && m_session->running() && m_session->cursorVisible()) {
        const VTermPos pos = m_session->cursor();
        uint32_t glyph = 0;
        if (m_focused) {
            const VTermScreenCell cell = m_session->cell(scrollback + pos.row, pos.col);
            if (cell.chars[0] > 0x20 && !continuation(cell))
                glyph = cell.chars[0];
        }
        const CursorKey ck{styleKey, glyph, m_cursorColor.rgba(), m_background.rgba(), m_focused};
        if (!root->hasCursorKey || !(root->cursorKey == ck) || !root->cursorTexture) {
            const qreal cursorW = qMax<qreal>(1.0, m_cellWidth);
            const int cw = qMax(1, int(std::ceil(cursorW * dpr)));
            const int ch = texH;
            QImage img(cw, ch, QImage::Format_ARGB32_Premultiplied);
            img.setDevicePixelRatio(dpr);
            img.fill(Qt::transparent);
            QPainter p(&img);
            const QRectF r(0.0, 0.0, cursorW, m_cellHeight);
            if (m_focused) {
                p.fillRect(r, m_cursorColor);
                if (glyph > 0x20) {
                    p.setFont(m_font);
                    p.setPen(m_background);
                    p.drawText(QPointF(0.0, m_ascent),
                               QString::fromUcs4(reinterpret_cast<const char32_t *>(&glyph), 1));
                }
            } else {
                p.setPen(m_cursorColor);
                p.setBrush(Qt::NoBrush);
                p.drawRect(r.adjusted(0.5, 0.5, -0.5, -0.5));
            }
            p.end();
            const auto opts = m_focused ? QQuickWindow::TextureIsOpaque : QQuickWindow::TextureHasAlphaChannel;
            root->cursorTexture.reset(win->createTextureFromImage(img, opts));
            root->cursorKey = ck;
            root->hasCursorKey = true;
        }
        if (root->cursorTexture) {
            if (!root->cursorNode) {
                root->cursorNode = new QSGSimpleTextureNode();
                root->cursorNode->setOwnsTexture(false);
            }
            root->cursorNode->setTexture(root->cursorTexture.get());
            root->cursorNode->setFiltering(QSGTexture::Nearest);
            root->cursorNode->setRect(QRectF(pos.col * m_cellWidth, pos.row * m_cellHeight + subPixel,
                                             m_cellWidth, m_cellHeight));
            if (!root->cursorAttached) {
                root->appendChildNode(root->cursorNode);
                root->cursorAttached = true;
            }
        }
    } else {
        root->hideCursor();
    }

    return root;
}

void TerminalView::keyPressEvent(QKeyEvent *event) {
    if (!m_session) {
        event->ignore();
        return;
    }
    const Qt::KeyboardModifiers mods = event->modifiers();
    const VTermModifier mod = modifiers(mods);

    // Cmd is for the app, never the agent: one with no shortcut does nothing.
    if (appKey != Qt::NoModifier && (mods & appKey)) {
        event->ignore();
        return;
    }

#ifndef Q_OS_MACOS
    // On Linux/Omarchy, Super+C and Super+V inject Ctrl+C and Ctrl+V (or
    // Ctrl+Shift+C / Ctrl+Shift+V if tagged as a terminal), sometimes while
    // Super (MetaModifier) is still physically held. Mask out Meta/Keypad
    // noise when matching clipboard chords.
    const Qt::KeyboardModifiers clipMods = mods & (Qt::ControlModifier | Qt::ShiftModifier | Qt::AltModifier);
    const bool isExplicitCopy =
        (clipMods == (Qt::ControlModifier | Qt::ShiftModifier) && event->key() == Qt::Key_C)
        || (clipMods == Qt::ControlModifier && event->key() == Qt::Key_Insert);
    const bool isSelectionCopy =
        clipMods == Qt::ControlModifier && event->key() == Qt::Key_C && m_hasSelection;
    if (isExplicitCopy || isSelectionCopy) {
        copy();
        event->accept();
        return;
    }
    // Never forward Super+Ctrl+C as ^C interrupt when nothing is selected.
    if (clipMods == Qt::ControlModifier && (mods & Qt::MetaModifier) && event->key() == Qt::Key_C) {
        event->accept();
        return;
    }
#endif

    if (!m_session->running()) {
        event->ignore();
        return;
    }

    // Reading back through the scrollback stays in the view.
    if (mods == Qt::ShiftModifier) {
        if (event->key() == Qt::Key_PageUp || event->key() == Qt::Key_PageDown) {
            scrollBy(event->key() == Qt::Key_PageUp ? m_rows - 1 : -(m_rows - 1));
            event->accept();
            return;
        }
        if (event->key() == Qt::Key_Home) {
            scrollToTop();
            event->accept();
            return;
        }
        if (event->key() == Qt::Key_End) {
            scrollToBottom();
            event->accept();
            return;
        }
    }

    // Paste from the clipboard (copied image files, plain text, or screenshots).
    // On Linux/Omarchy, Super+V sends Ctrl+V (or Ctrl+Shift+V); handling it here
    // prevents raw ^V from reaching agents (which treat ^V as image-only paste).
    // On macOS, Cmd+V is universal paste (via Main.qml Shortcut) and physical
    // Ctrl+V stays image-only so raw ^V still works for text.
#ifdef Q_OS_MACOS
    if (mods == controlKey && event->key() == Qt::Key_V) {
        const QClipboard *cb = QGuiApplication::clipboard();
        if (cb && cb->text().isEmpty() && pasteClipboard(true)) {
            event->accept();
            return;
        }
    }
#else
    const bool isPaste =
        (clipMods == Qt::ControlModifier && event->key() == Qt::Key_V)
        || (clipMods == (Qt::ControlModifier | Qt::ShiftModifier) && event->key() == Qt::Key_V)
        || (clipMods == Qt::ShiftModifier && event->key() == Qt::Key_Insert);
    if (isPaste) {
        pasteClipboard(false);
        event->accept();
        return;
    }
#endif

    VTermKey key = VTERM_KEY_NONE;
    switch (event->key()) {
    case Qt::Key_Return:
    case Qt::Key_Enter: key = VTERM_KEY_ENTER; break;
    case Qt::Key_Tab: key = VTERM_KEY_TAB; break;
    case Qt::Key_Backtab: key = VTERM_KEY_TAB; break;
    case Qt::Key_Backspace: key = VTERM_KEY_BACKSPACE; break;
    case Qt::Key_Escape: key = VTERM_KEY_ESCAPE; break;
    case Qt::Key_Up: key = VTERM_KEY_UP; break;
    case Qt::Key_Down: key = VTERM_KEY_DOWN; break;
    case Qt::Key_Left: key = VTERM_KEY_LEFT; break;
    case Qt::Key_Right: key = VTERM_KEY_RIGHT; break;
    case Qt::Key_Insert: key = VTERM_KEY_INS; break;
    case Qt::Key_Delete: key = VTERM_KEY_DEL; break;
    case Qt::Key_Home: key = VTERM_KEY_HOME; break;
    case Qt::Key_End: key = VTERM_KEY_END; break;
    case Qt::Key_PageUp: key = VTERM_KEY_PAGEUP; break;
    case Qt::Key_PageDown: key = VTERM_KEY_PAGEDOWN; break;
    default:
        if (event->key() >= Qt::Key_F1 && event->key() <= Qt::Key_F12)
            key = VTermKey(VTERM_KEY_FUNCTION(event->key() - Qt::Key_F1 + 1));
        break;
    }

    if (key != VTERM_KEY_NONE) {
        m_session->key(key, event->key() == Qt::Key_Backtab ? VTermModifier(mod | VTERM_MOD_SHIFT) : mod);
    } else if ((mods & controlKey) && event->key() >= Qt::Key_A && event->key() <= Qt::Key_Z) {
        // Ctrl and a letter is the letter's control code whatever the layout
        // makes of Shift.
        const uint32_t letter = uint32_t('a' + (event->key() - Qt::Key_A));
        m_session->character(letter, VTermModifier(mod & ~VTERM_MOD_SHIFT));
    } else if ((mods & controlKey) && event->key() == Qt::Key_Space) {
        m_session->writeRaw(QByteArray(1, '\0'));
    } else {
        const QString text = event->text();
        if (text.isEmpty()) {
            event->ignore();
            return;
        }
        for (const char32_t c : text.toUcs4()) {
            if (c < 0x20 || c == 0x7f)
                m_session->writeRaw(QByteArray(1, char(c)));
            else
                m_session->character(c, altPrefixesText && (mods & Qt::AltModifier) ? VTERM_MOD_ALT : VTERM_MOD_NONE);
        }
    }
    event->accept();
    clearSelection();
    scrollToBottom();
}

void TerminalView::inputMethodEvent(QInputMethodEvent *event) {
    if (m_session && m_session->running()) {
        for (const char32_t c : event->commitString().toUcs4())
            m_session->character(c, VTERM_MOD_NONE);
        scrollToBottom();
    }
    event->accept();
}

QVariant TerminalView::inputMethodQuery(Qt::InputMethodQuery query) const {
    switch (query) {
    case Qt::ImEnabled:
        return true;
    case Qt::ImCursorRectangle:
        if (m_session) {
            const VTermPos pos = m_session->cursor();
            return QRectF(pos.col * m_cellWidth, pos.row * m_cellHeight, m_cellWidth, m_cellHeight);
        }
        return QRectF();
    case Qt::ImFont:
        return m_font;
    default:
        return QQuickItem::inputMethodQuery(query);
    }
}

TerminalView::Cell TerminalView::cellAt(QPointF point) const {
    const int scrollback = m_session ? m_session->scrollbackLines() : 0;
    const int wholeLines = int(std::floor(m_scrollPixels / m_cellHeight));
    const qreal subPixel = m_scrollPixels - wholeLines * m_cellHeight;
    const int row = int(std::floor((point.y() - subPixel) / m_cellHeight));
    const int line = qBound(0, scrollback - wholeLines + row, scrollback + m_rows - 1);
    const int col = qBound(0, int(point.x() / m_cellWidth), m_cols - 1);
    return {line, col};
}

bool TerminalView::forwardsMouse(Qt::KeyboardModifiers modifiers) const {
    // Shift always selects, as in other terminals, even when the agent has
    // asked for the mouse.
    return m_session && m_session->running() && m_session->wantsMouse() && !(modifiers & Qt::ShiftModifier)
        && m_scrollPixels < 0.5;
}

void TerminalView::mousePressEvent(QMouseEvent *event) {
    forceActiveFocus(Qt::MouseFocusReason);
    stopSmoothScroll();
    if (!m_session)
        return;
    const Cell cell = cellAt(event->position());
    if (forwardsMouse(event->modifiers())) {
        const int button = event->button() == Qt::LeftButton ? 1 : event->button() == Qt::MiddleButton ? 2 : 3;
        m_mouseButtons |= event->button();
        const int row = cell.line - m_session->scrollbackLines();
        m_session->mouseMove(row, cell.col, modifiers(event->modifiers()));
        m_session->mouseButton(button, true, modifiers(event->modifiers()));
        event->accept();
        return;
    }
    if (event->button() == Qt::MiddleButton) {
        const QString text = QGuiApplication::clipboard()->text(QClipboard::Selection);
        if (!text.isEmpty() && m_session->running())
            m_session->paste(text);
        event->accept();
        return;
    }
    if (event->button() != Qt::LeftButton) {
        event->ignore();
        return;
    }
    m_hasSelection = false;
    m_selecting = true;
    m_anchor = m_head = cell;
    emit selectionChanged();
    update();
    event->accept();
}

void TerminalView::mouseMoveEvent(QMouseEvent *event) {
    if (!m_session)
        return;
    const Cell cell = cellAt(event->position());
    if (m_mouseButtons) {
        m_session->mouseMove(cell.line - m_session->scrollbackLines(), cell.col, modifiers(event->modifiers()));
        return;
    }
    if (m_selecting) {
        // Dragging past an edge reads on through the scrollback.
        if (event->position().y() < 0)
            scrollBy(1);
        else if (event->position().y() > height())
            scrollBy(-1);
        m_head = cellAt(event->position());
        update();
    }
}

void TerminalView::mouseReleaseEvent(QMouseEvent *event) {
    if (!m_session)
        return;
    if (m_mouseButtons & event->button()) {
        m_mouseButtons &= ~int(event->button());
        const Cell cell = cellAt(event->position());
        const int button = event->button() == Qt::LeftButton ? 1 : event->button() == Qt::MiddleButton ? 2 : 3;
        m_session->mouseMove(cell.line - m_session->scrollbackLines(), cell.col, modifiers(event->modifiers()));
        m_session->mouseButton(button, false, modifiers(event->modifiers()));
        return;
    }
    if (!m_selecting)
        return;
    m_selecting = false;
    m_hasSelection = m_anchor.line != m_head.line || m_anchor.col != m_head.col;
    if (m_hasSelection)
        QGuiApplication::clipboard()->setText(selectedText(), QClipboard::Selection);
    emit selectionChanged();
    update();
}

void TerminalView::mouseDoubleClickEvent(QMouseEvent *event) {
    if (!m_session || forwardsMouse(event->modifiers()) || event->button() != Qt::LeftButton) {
        mousePressEvent(event);
        return;
    }
    // A word is a run of anything but spaces, so a path or URL selects whole.
    const Cell at = cellAt(event->position());
    auto blank = [&](int col) {
        const VTermScreenCell cell = m_session->cell(at.line, col);
        return cell.chars[0] == 0 || cell.chars[0] == ' ';
    };
    if (blank(at.col))
        return;
    int from = at.col, to = at.col;
    while (from > 0 && !blank(from - 1))
        --from;
    while (to < m_cols - 1 && !blank(to + 1))
        ++to;
    m_anchor = {at.line, from};
    m_head = {at.line, to};
    m_selecting = false;
    m_hasSelection = true;
    QGuiApplication::clipboard()->setText(selectedText(), QClipboard::Selection);
    emit selectionChanged();
    update();
}

void TerminalView::forwardWheelLines(qreal deltaPx, QPointF pos, Qt::KeyboardModifiers mods) {
    if (!m_session || m_cellHeight <= 0.0)
        return;
    const bool forward = forwardsMouse(mods);
    const bool altArrows = !forward && m_session->altScreen() && m_session->running();
    if (!forward && !altArrows)
        return;
    const qreal deltaLines = deltaPx / m_cellHeight;
    if ((deltaLines > 0 && m_wheelRemainder < 0) || (deltaLines < 0 && m_wheelRemainder > 0))
        m_wheelRemainder = 0.0;
    m_wheelRemainder += deltaLines;
    const int steps = int(std::trunc(m_wheelRemainder));
    if (steps == 0)
        return;
    m_wheelRemainder -= steps;
    // Cap per-tick burst so fast flicks stay crisp without flooding remote SSH PTYs.
    const int clamped = qBound(-12, steps, 12);
    if (forward) {
        const Cell cell = cellAt(pos);
        m_session->mouseMove(cell.line - m_session->scrollbackLines(), cell.col, VTERM_MOD_NONE);
        for (int i = 0; i < qAbs(clamped); ++i)
            m_session->mouseButton(clamped > 0 ? 4 : 5, true, VTERM_MOD_NONE);
    } else {
        for (int i = 0; i < qAbs(clamped); ++i)
            m_session->key(clamped > 0 ? VTERM_KEY_UP : VTERM_KEY_DOWN, VTERM_MOD_NONE);
    }
}

void TerminalView::wheelEvent(QWheelEvent *event) {
    if (!m_session)
        return;

    const Qt::ScrollPhase phase = event->phase();
    const int pixelY = event->pixelDelta().y();
    const int angleY = event->angleDelta().y();
    const bool forward = forwardsMouse(event->modifiers());
    const bool altArrows = !forward && m_session->altScreen() && m_session->running();
    const bool tuiMode = forward || altArrows;

    if (phase == Qt::ScrollMomentum) {
        // OS (macOS) is supplying native momentum; disable synthetic inertia.
        m_sawOsMomentum = true;
        m_gestureActive = false;
        stopSmoothScroll();
    } else if (phase == Qt::ScrollBegin) {
        stopSmoothScroll();
        m_wheelRemainder = 0.0;
        m_gestureVelocity = 0.0;
        m_lastVisualVelocity = 0.0;
        m_gestureActive = true;
        m_lastWheelClock.invalidate();
    } else if (phase == Qt::ScrollEnd) {
        const bool hadGesture = m_gestureActive;
        m_gestureActive = false;
#ifndef Q_OS_MACOS
        if (hadGesture && !m_sawOsMomentum && m_lastWheelClock.isValid() && m_lastWheelClock.elapsed() < 80
            && qAbs(m_lastVisualVelocity) > 0.18) {
            startKineticInertia(m_lastVisualVelocity, tuiMode, event->position());
        }
#else
        Q_UNUSED(hadGesture);
#endif
        m_gestureVelocity = 0.0;
        m_lastVisualVelocity = 0.0;
        m_lastWheelClock.invalidate();
        if (pixelY == 0 && angleY == 0) {
            event->accept();
            return;
        }
    }

    // Prefer Wayland / trackpad pixelDelta when present; otherwise convert
    // angleDelta (120 units = 1 standard detent = 3 lines, scaled for high-res
    // wheels so small sub-detent deltas are preserved rather than truncated).
    qreal deltaPx = 0.0;
    bool discreteNotch = false;
    if (pixelY != 0) {
        const qreal basePx = qreal(pixelY) * touchpadScrollMultiplier() * m_scrollSpeed;
        qreal accel = 1.0;
        if (phase != Qt::ScrollMomentum && phase != Qt::ScrollEnd) {
            if (m_lastWheelClock.isValid()) {
                const qint64 elapsedMs = m_lastWheelClock.restart();
                if (elapsedMs >= 1 && elapsedMs <= 100) {
                    const qreal instVel = basePx / qreal(elapsedMs);
                    if (qFuzzyIsNull(m_gestureVelocity)
                        || (instVel > 0 && m_gestureVelocity < 0)
                        || (instVel < 0 && m_gestureVelocity > 0))
                        m_gestureVelocity = instVel;
                    else
                        m_gestureVelocity = m_gestureVelocity * 0.6 + instVel * 0.4;
                    const qreal speed = qAbs(m_gestureVelocity);
                    if (speed > 0.35)
                        accel = 1.0 + qMin<qreal>(2.0, (speed - 0.35) * 0.9);
                    m_lastVisualVelocity = m_gestureVelocity * accel;
                } else if (elapsedMs > 100) {
                    m_gestureVelocity = 0.0;
                    m_lastVisualVelocity = 0.0;
                }
            } else {
                m_lastWheelClock.start();
                m_gestureActive = true;
            }
        }
        deltaPx = basePx * accel;
    } else if (angleY != 0) {
        deltaPx = (qreal(angleY) / 120.0) * 3.0 * m_cellHeight * m_scrollSpeed;
        discreteNotch = qAbs(angleY) >= 120;
        m_gestureActive = false;
        m_gestureVelocity = 0.0;
        m_lastVisualVelocity = 0.0;
        m_lastWheelClock.invalidate();
    } else {
        event->accept();
        return;
    }

    if (tuiMode) {
        stopSmoothScroll();
        forwardWheelLines(deltaPx, event->position(), event->modifiers());
        event->accept();
        return;
    }

    if (discreteNotch) {
        const qreal base = m_smoothActive ? m_targetScrollPixels : m_scrollPixels;
        animateScrollTo(base + deltaPx);
    } else {
        stopSmoothScroll();
        setScrollPixels(m_scrollPixels + deltaPx);
    }
    event->accept();
}

void TerminalView::focusInEvent(QFocusEvent *event) {
    QQuickItem::focusInEvent(event);
    m_focused = true;
    update();
}

void TerminalView::focusOutEvent(QFocusEvent *event) {
    QQuickItem::focusOutEvent(event);
    m_focused = false;
    update();
}

QString TerminalView::selectedText() const {
    if (!m_session || (!m_hasSelection && !m_selecting))
        return {};
    Cell from = m_anchor, to = m_head;
    if (to.line < from.line || (to.line == from.line && to.col < from.col))
        std::swap(from, to);
    return m_session->text(from.line, from.col, to.line, to.col);
}

void TerminalView::copy() {
    const QString text = selectedText();
    if (!text.isEmpty())
        QGuiApplication::clipboard()->setText(text);
}

void TerminalView::pasteLocalPath(const QString &path) {
    if (!m_session || !m_session->running() || path.isEmpty())
        return;
    const QFileInfo info(path);
    const bool remote = m_session->host() && !m_session->host()->isLocal();
    if (remote && info.isFile() && isMediaExtension(info.suffix())) {
        if (info.size() > 0 && info.size() <= 256LL * 1024 * 1024) {
            m_session->pasteMediaFile(info.absoluteFilePath());
            return;
        }
    }
    m_session->paste(quotePathIfNeeded(path));
}

bool TerminalView::pasteMimeData(const QMimeData *mime, bool imagesOnly) {
    if (!m_session || !m_session->running() || !mime)
        return false;

    const QStringList mediaFiles = localMediaFiles(mime);
    if (!mediaFiles.isEmpty()) {
        const bool remote = m_session->host() && !m_session->host()->isLocal();
        if (remote) {
            for (const QString &file : mediaFiles)
                pasteLocalPath(file);
        } else {
            QStringList quoted;
            for (const QString &file : mediaFiles)
                quoted << quotePathIfNeeded(file);
            m_session->paste(quoted.join(QLatin1Char(' ')));
        }
        clearSelection();
        scrollToBottom();
        return true;
    }

    if (!imagesOnly) {
        QString text = mime->text();
        if (text.isEmpty()) {
            if (const QClipboard *cb = QGuiApplication::clipboard(); cb && mime == cb->mimeData())
                text = cb->text();
        }
        if (!text.isEmpty()) {
            m_session->paste(text);
            clearSelection();
            scrollToBottom();
            return true;
        }
    }

    QByteArray imageBytes;
    QString ext;
    if (extractImageBytes(mime, &imageBytes, &ext)) {
        m_session->pasteImage(imageBytes, ext);
        clearSelection();
        scrollToBottom();
        return true;
    }

    // Fallback: QClipboard::image() can still yield an image on some platforms
    // even when mimeData()->hasImage() wasn't populated directly.
    if (const QClipboard *cb = QGuiApplication::clipboard(); cb && mime == cb->mimeData()) {
        const QImage img = cb->image();
        if (!img.isNull()) {
            QByteArray encoded;
            QBuffer buf(&encoded);
            buf.open(QIODevice::WriteOnly);
            if (img.save(&buf, "PNG") && !encoded.isEmpty()) {
                m_session->pasteImage(encoded, QStringLiteral("png"));
                clearSelection();
                scrollToBottom();
                return true;
            }
        }
    }
    return false;
}

bool TerminalView::pasteClipboard(bool imagesOnly) {
    if (!m_session || !m_session->running())
        return false;
    const QClipboard *cb = QGuiApplication::clipboard();
    if (!cb)
        return false;
    if (const QMimeData *mime = cb->mimeData(); mime && pasteMimeData(mime, imagesOnly))
        return true;
    if (!imagesOnly) {
        const QString text = cb->text();
        if (!text.isEmpty()) {
            m_session->paste(text);
            clearSelection();
            scrollToBottom();
            return true;
        }
    }
    return false;
}

void TerminalView::paste() {
    pasteClipboard(false);
}

void TerminalView::dragEnterEvent(QDragEnterEvent *event) {
    const QMimeData *mime = event->mimeData();
    if (m_session && m_session->running() && mime && (mime->hasUrls() || mime->hasImage()
                                                      || mime->hasFormat(QStringLiteral("image/png"))
                                                      || mime->hasFormat(QStringLiteral("image/jpeg"))
                                                      || mime->hasFormat(QStringLiteral("image/webp")))) {
        event->acceptProposedAction();
    } else {
        event->ignore();
    }
}

void TerminalView::dropEvent(QDropEvent *event) {
    if (!m_session || !m_session->running()) {
        event->ignore();
        return;
    }
    const QMimeData *mime = event->mimeData();
    if (!mime) {
        event->ignore();
        return;
    }
    if (pasteMimeData(mime, true)) {
        event->acceptProposedAction();
        return;
    }
    if (mime->hasUrls()) {
        QStringList paths;
        for (const QUrl &url : mime->urls())
            if (url.isLocalFile())
                paths << quotePathIfNeeded(url.toLocalFile());
        if (!paths.isEmpty()) {
            m_session->paste(paths.join(QLatin1Char(' ')));
            clearSelection();
            scrollToBottom();
            event->acceptProposedAction();
            return;
        }
    }
    event->ignore();
}

int TerminalView::scrollOffset() const { return int(std::round(m_scrollPixels / m_cellHeight)); }

qreal TerminalView::maxScrollPixels() const {
    return m_session ? qreal(m_session->scrollbackLines()) * m_cellHeight : 0.0;
}

qreal TerminalView::scrollPosition() const {
    const qreal maxPx = maxScrollPixels();
    if (maxPx <= 0.0)
        return 1.0;
    return qBound(0.0, 1.0 - (m_scrollPixels / maxPx), 1.0);
}

void TerminalView::setScrollPosition(qreal position) {
    stopSmoothScroll();
    const qreal maxPx = maxScrollPixels();
    setScrollPixels((1.0 - qBound(0.0, position, 1.0)) * maxPx);
}

qreal TerminalView::visibleFraction() const {
    const int sb = scrollbackLines();
    if (sb <= 0)
        return 1.0;
    return qBound(0.02, qreal(m_rows) / qreal(m_rows + sb), 1.0);
}

void TerminalView::scrollBy(int lines) {
    if (m_session) {
        stopSmoothScroll();
        setScrollPixels(m_scrollPixels + qreal(lines) * m_cellHeight);
    }
}

void TerminalView::scrollByPixels(qreal pixels) {
    if (m_session) {
        stopSmoothScroll();
        setScrollPixels(m_scrollPixels + pixels);
    }
}

void TerminalView::scrollToTop() {
    stopSmoothScroll();
    setScrollPixels(maxScrollPixels());
}

void TerminalView::scrollToBottom() {
    stopSmoothScroll();
    setScrollPixels(0.0);
}

void TerminalView::setScrollPixels(qreal pixels) {
    pixels = qBound(0.0, pixels, maxScrollPixels());
    if (qAbs(pixels - m_scrollPixels) < 0.01)
        return;
    m_scrollPixels = pixels;
    emit scrollOffsetChanged();
    update();
}

void TerminalView::animateScrollTo(qreal targetPixels) {
    const qreal clamped = qBound(0.0, targetPixels, maxScrollPixels());
    if (qAbs(clamped - m_scrollPixels) < 0.5) {
        stopSmoothScroll();
        setScrollPixels(clamped);
        return;
    }
    m_inertiaActive = false;
    m_targetScrollPixels = clamped;
    if (!m_smoothActive) {
        m_smoothActive = true;
        m_smoothClock.start();
        m_smoothTimer.start();
        // Take an immediate first step so there is zero frame-1 latency.
        stepSmoothScroll();
    }
}

void TerminalView::startKineticInertia(qreal velocityPxPerMs, bool forTui, QPointF tuiPos) {
    const qreal capped = qBound<qreal>(-6.0, velocityPxPerMs, 6.0);
    if (qAbs(capped) < 0.18)
        return;
    m_smoothActive = false;
    m_inertiaActive = true;
    m_inertiaVelocity = capped;
    m_inertiaForTui = forTui;
    m_inertiaTuiPos = tuiPos;
    m_smoothClock.start();
    if (!m_smoothTimer.isActive())
        m_smoothTimer.start();
}

void TerminalView::stepSmoothScroll() {
    if (m_inertiaActive) {
        const qreal dt = qBound<qreal>(4.0, qreal(m_smoothClock.restart()), 32.0);
        const qreal deltaPx = m_inertiaVelocity * dt;
        // Exponential friction (~260ms time constant: smooth, natural touchpad glide).
        m_inertiaVelocity *= std::exp(-dt / 260.0);
        if (m_inertiaForTui) {
            if (!m_session || !m_session->running() || (!forwardsMouse(Qt::NoModifier) && !m_session->altScreen())) {
                stopSmoothScroll();
                return;
            }
            forwardWheelLines(deltaPx, m_inertiaTuiPos, Qt::NoModifier);
            if (qAbs(m_inertiaVelocity) < 0.04)
                stopSmoothScroll();
            return;
        }
        const qreal before = m_scrollPixels;
        setScrollPixels(before + deltaPx);
        const bool hitEdge = qAbs(m_scrollPixels - before) < 0.005 && qAbs(deltaPx) >= 0.05;
        if (hitEdge || qAbs(m_inertiaVelocity) < 0.03)
            stopSmoothScroll();
        return;
    }

    if (!m_smoothActive)
        return;
    const qreal dt = qBound<qreal>(4.0, qreal(m_smoothClock.restart()), 32.0);
    // Exponential ease-out (~28ms time constant: fast, crisp, settles in ~90ms).
    const qreal factor = 1.0 - std::exp(-dt / 28.0);
    const qreal remaining = m_targetScrollPixels - m_scrollPixels;
    if (qAbs(remaining) < 0.5) {
        const qreal dest = m_targetScrollPixels;
        stopSmoothScroll();
        setScrollPixels(dest);
        return;
    }
    setScrollPixels(m_scrollPixels + remaining * factor);
}

void TerminalView::stopSmoothScroll() {
    m_smoothActive = false;
    m_inertiaActive = false;
    m_inertiaVelocity = 0.0;
    m_smoothTimer.stop();
}

void TerminalView::clearSelection() {
    if (!m_hasSelection && !m_selecting)
        return;
    m_hasSelection = m_selecting = false;
    emit selectionChanged();
    update();
}
