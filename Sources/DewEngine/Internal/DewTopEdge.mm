// Column-by-column measurement of the page's top edge for the unified top bar's band. The engine only measures; DewCore's
// `PageTopEdge.toolbarAppearance()` decides whether the band can continue the edge (flat color or smooth ramp).
#import "DewInternal.h"

#include <algorithm>
#include <cmath>

@implementation DewTopEdge

- (instancetype)initWithColumns:(NSData*)columns
                          count:(NSInteger)count
                           ends:(NSData*)ends
                          start:(double)start
                            end:(double)end
                         varies:(BOOL)varies {
  if ((self = [super init])) {
    _columns = [columns copy];
    _columnCount = count;
    _ends = [ends copy];
    _start = start;
    _end = end;
    _varies = varies;
  }
  return self;
}

- (BOOL)isEqual:(id)object {
  if (object == self) {
    return YES;
  }
  if (![object isKindOfClass:[DewTopEdge class]]) {
    return NO;
  }
  DewTopEdge* other = object;
  return _columnCount == other->_columnCount && _start == other->_start && _end == other->_end &&
         [_columns isEqualToData:other->_columns] && [_ends isEqualToData:other->_ends];
}

- (NSUInteger)hash {
  return _columns.hash ^ (NSUInteger)_columnCount;
}

@end

namespace {

constexpr int kFloatsPerColumn = 11;
constexpr size_t kMaxColumns = 64;
// The band only needs a color to 1/255. The statistics stay exact (the classifier's limits apply to them); an unchanged
// page captured again gives the same pixels, so the same measurement either way.
float Channel(double sum, double count) {
  return count > 0 ? (float)(std::round(sum / count) / 255.0) : 0;
}

struct Sums {
  double r = 0, g = 0, b = 0, n = 0;
  void add(const uint8_t* p) {
    r += p[0];
    g += p[1];
    b += p[2];
    n += 1;
  }
};

}  // namespace

DewTopEdge* DewMeasureTopEdge(const uint8_t* rgba, size_t width, size_t height, size_t gutterLeft, size_t gutterRight,
                            double scale) {
  if (!rgba || height == 0 || gutterLeft + gutterRight >= width) {
    return nil;
  }
  const size_t x0 = gutterLeft, x1 = width - gutterRight;
  const size_t measured = x1 - x0;
  // Columns at least 4 CSS px wide, at most 64 across the page.
  const size_t minWidth = std::max<size_t>(1, (size_t)std::ceil(4 * std::max(1.0, scale)));
  const size_t count = std::min(kMaxColumns, measured / minWidth);
  if (count < 2) {
    return nil;
  }
  auto pixel = [&](size_t x, size_t y) { return rgba + (y * width + x) * 4; };
  auto opaque = [](const uint8_t* p) { return p[3] >= 128; };

  NSMutableData* data = [NSMutableData dataWithLength:count * kFloatsPerColumn * sizeof(float)];
  float* out = (float*)data.mutableBytes;
  for (size_t c = 0; c < count; ++c) {
    const size_t a = x0 + measured * c / count, b = x0 + measured * (c + 1) / count;
    Sums all, top, bottom;
    for (size_t y = 0; y < height; ++y) {
      for (size_t x = a; x < b; ++x) {
        const uint8_t* p = pixel(x, y);
        if (!opaque(p)) {
          continue;
        }
        all.add(p);
        if (y == 0) {
          top.add(p);
        }
        if (y == height - 1) {
          bottom.add(p);
        }
      }
    }
    const double total = (double)(height * (b - a));
    const double mr = all.n > 0 ? all.r / all.n : 0, mg = all.n > 0 ? all.g / all.n : 0, mb = all.n > 0 ? all.b / all.n : 0;
    double vr = 0, vg = 0, vb = 0, within = 0;
    for (size_t y = 0; y < height; ++y) {
      for (size_t x = a; x < b; ++x) {
        const uint8_t* p = pixel(x, y);
        if (!opaque(p)) {
          continue;  // unpainted pixels count against `within`
        }
        const double dr = p[0] - mr, dg = p[1] - mg, db = p[2] - mb;
        vr += dr * dr;
        vg += dg * dg;
        vb += db * db;
        if (std::fabs(dr) <= 8 && std::fabs(dg) <= 8 && std::fabs(db) <= 8) {
          within += 1;
        }
      }
    }
    const double n = std::max(1.0, all.n);
    const double deviation = std::sqrt(std::max({vr, vg, vb}) / n) / 255.0;
    float* o = out + c * kFloatsPerColumn;
    o[0] = Channel(all.r, all.n);
    o[1] = Channel(all.g, all.n);
    o[2] = Channel(all.b, all.n);
    o[3] = top.n > 0 ? Channel(top.r, top.n) : o[0];
    o[4] = top.n > 0 ? Channel(top.g, top.n) : o[1];
    o[5] = top.n > 0 ? Channel(top.b, top.n) : o[2];
    o[6] = bottom.n > 0 ? Channel(bottom.r, bottom.n) : o[0];
    o[7] = bottom.n > 0 ? Channel(bottom.g, bottom.n) : o[1];
    o[8] = bottom.n > 0 ? Channel(bottom.b, bottom.n) : o[2];
    o[9] = (float)deviation;
    o[10] = (float)(total > 0 ? within / total : 0);
  }

  // The edge's real ends: the first and last 2 CSS px (the columns' means sit at their centers).
  const size_t endWidth = std::min(measured / 2, std::max<size_t>(1, (size_t)std::ceil(2 * std::max(1.0, scale))));
  Sums lead, trail;
  for (size_t y = 0; y < height; ++y) {
    for (size_t x = x0; x < x0 + endWidth; ++x) {
      if (opaque(pixel(x, y))) {
        lead.add(pixel(x, y));
      }
    }
    for (size_t x = x1 - endWidth; x < x1; ++x) {
      if (opaque(pixel(x, y))) {
        trail.add(pixel(x, y));
      }
    }
  }
  const float ends[6] = {Channel(lead.r, lead.n),   Channel(lead.g, lead.n),   Channel(lead.b, lead.n),
                         Channel(trail.r, trail.n), Channel(trail.g, trail.n), Channel(trail.b, trail.n)};
  BOOL varies = NO;
  for (size_t c = 0; c < count && !varies; ++c) {
    for (int k = 0; k < 3; ++k) {
      varies |= std::fabs(out[c * kFloatsPerColumn + k] - out[k]) > 2.5f / 255;
    }
  }
  return [[DewTopEdge alloc] initWithColumns:data
                                      count:(NSInteger)count
                                       ends:[NSData dataWithBytes:ends length:sizeof(ends)]
                                      start:(double)x0 / (double)width
                                        end:(double)x1 / (double)width
                                     varies:varies];
}
