// The proxy pass over every layer route `PaintingContext` has, one at a time.
//
// `flutter test test/proxy_walk_layers_test.dart`
//
// `ProxyWalkContext` flattens layers onto one canvas, and every flattening is a
// re-implementation of what the engine does at composite time. Ordinary scenes
// reach the common routes; this file reaches the rest by name, because a route
// that no scene happens to use is a route nobody has compared:
//
//  1. **Every route the pass claims to reproduce, reproduces.** Each arm is a
//     pass compared byte for byte with the engine's own capture of the same
//     tree — the typed `push*` overrides through real widgets, and the
//     `pushLayer` switch through a render object that hands it each layer type
//     directly. A layer whose effect was ignored would still draw its content,
//     so every fixture is chosen so that the effect changes pixels: the control
//     is the same pass with the effect stripped, and it has to differ.
//  2. **Every route it cannot reproduce is named in the log** — and nothing
//     else is, so an unhandled list that grew by accident fails here.
//  3. **The live tree is left as found.** A layer the pass had to mint, a
//     throwing `paint`, an offset written into a live layer: each is checked
//     with `invariants.dart`, not assumed.
//
// Breaks, each undone by swapping the string back:
//  - in `_ShaderMask.end`, `..translate(maskRect.left, maskRect.top)` ->
//    `..translate(0, 0)`: the mask is drawn in the layer's space rather than
//    its own, and the arm with the `ShaderMask` off the origin differs by
//    9000 px;
//  - in `_effectOf`, `!_ShaderMask.staysInside.contains(blend)` -> `false`:
//    a shader mask under src, srcOver and every other mode that paints over a
//    transparent destination goes unnamed, though the pass paints it across
//    the whole mask rect and the engine only over the child;
//  - in `_compositedEffect`, `_FilterAt(offset, ` -> `_SaveLayer(`: a
//    composited image filter is applied about the canvas's origin rather than
//    its layer's, and the scaled `ImageFiltered` off the origin lands at half
//    its offset;
//  - in `_compositedEffect`, the `_noteFilter();` before
//    `return _FilterAt(` -> nothing, or in `_effectOf`'s `ImageFilterLayer`
//    case the one before `return _OffsetThen(` -> nothing: an image filter
//    under a live alpha goes uncounted on that route, and the fold arm says
//    which;
//  - in `ProxyWalkContext._live`, `alpha > 0 && alpha < 255` -> `alpha < 255`:
//    an alpha of 0 is counted open on every route that paints under it, and
//    the zero-alpha arm sees a colour filter counted as folded;
//  - in `pushOpacity`, `if (alpha < 255) {` -> `if (false) {`, or in
//    `_effectOf`, the `log.compositedEffectsApplied++;` before the image
//    filter's `return _OffsetThen(` -> nothing: that route stops counting what
//    it applies, and the counting arm names the case. (Before this rule
//    `pushLayer` also counted an opacity at 255, which the arm's 255 cases
//    catch.)
//  - in `pushOpacity`, the `if (alpha < 255) {` around `canvas.saveLayer` ->
//    `if (true) {`: a full alpha opens a layer the engine does not, and the
//    clearing child leaves the page intact by 2400 px.

import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:g1455/g1455.dart';
import 'package:g1455/src/proxy/proxy_walk.dart';

import 'invariants.dart';

const Size kArea = Size(120, 120);
const Color kPage = Color(0xFF102030);
const Color kRed = Color(0xFFE02020);
const Color kGreen = Color(0xFF20C060);
const Color kBlue = Color(0xFF3050E0);

void main() {
  group('typed routes, through real widgets', () {
    final Map<String, Widget Function(Widget content)> exact = <String, Widget Function(Widget)>{
      'ClipPath': (Widget c) => ClipPath(clipper: const _Triangle(), child: c),
      'ClipRSuperellipse': (Widget c) =>
          ClipRSuperellipse(borderRadius: const BorderRadius.all(Radius.circular(30)), child: c),
      'Transform': (Widget c) => Transform.rotate(angle: 0.3, child: c),
      'ColorFiltered': (Widget c) => ColorFiltered(
        colorFilter: const ColorFilter.mode(Color(0xFF00FFFF), BlendMode.modulate),
        child: c,
      ),
      'ShaderMask': (Widget c) => ShaderMask(
        shaderCallback: (Rect r) => const LinearGradient(
          colors: <Color>[Color(0xFFFFFFFF), Color(0x00FFFFFF)],
        ).createShader(r),
        blendMode: BlendMode.dstIn,
        child: c,
      ),
      // Off the origin, because the shader is built at `Offset.zero & size` and
      // the engine draws it from the mask rect's corner: at the origin a mask
      // drawn in the layer's space and one drawn in its own are the same.
      'ShaderMask at an offset': (Widget c) => Padding(
        padding: const EdgeInsets.only(left: 30, top: 20),
        child: ShaderMask(
          shaderCallback: (Rect r) => const LinearGradient(
            colors: <Color>[Color(0xFFFFFFFF), Color(0x00FFFFFF)],
          ).createShader(r),
          blendMode: BlendMode.dstIn,
          child: c,
        ),
      ),
      // A scale, because a blur or a translate is the same about any origin and
      // could not tell a filter applied about the layer's offset from one
      // applied about the canvas's. `FilterQuality.none`, because a matrix
      // filter that samples is not byte-exact on Skia even at the origin (#31).
      'ImageFiltered at an offset': (Widget c) => Padding(
        padding: const EdgeInsets.only(left: 30, top: 20),
        child: ImageFiltered(
          imageFilter: ui.ImageFilter.matrix(
            Matrix4.diagonal3Values(0.5, 0.5, 1).storage,
            filterQuality: FilterQuality.none,
          ),
          child: c,
        ),
      ),
      'SliverOpacity': (Widget c) => CustomScrollView(
        slivers: <Widget>[
          SliverOpacity(
            opacity: 0.5,
            sliver: SliverToBoxAdapter(
              child: SizedBox.fromSize(size: kArea, child: c),
            ),
          ),
        ],
      ),
    };

    for (final MapEntry<String, Widget Function(Widget)> e in exact.entries) {
      testWidgets('${e.key}: the pass equals the engine capture, and the effect is visible', (
        WidgetTester tester,
      ) async {
        final _Shot plain = await _shoot(tester, _scene());
        final _Shot effect = await _shoot(tester, e.value(_scene()));
        expect(effect.log.errors, isEmpty);
        expect(effect.log.unhandledLayers, isEmpty);
        expect(effect.log.childContextsRequested, isEmpty);
        expect(effect.log.layersMinted, 0, reason: 'a push* override did not hand back the caller\'s layer');
        expect(effect.liveTreeChanges, isEmpty);
        expect(
          await _differing(tester, plain.stock, effect.stock),
          greaterThan(0),
          reason: 'the fixture cannot tell a reproduced effect from an ignored one',
        );
        expect(await _differing(tester, effect.stock, effect.pass), 0);
        plain.dispose();
        effect.dispose();
      });
    }

    // The engine's shader-mask layer covers the children's paint bounds and the
    // pass's covers the whole mask rect, so a mode that paints over a
    // transparent destination paints the mask where the children did not. The
    // fixture is a 60 x 60 mask over a 20 x 20 child, so that region is most of
    // the mask. Each mode is either exact here or named, and a named one has to
    // diverge: naming a mode that does not would send its subtree to the stock
    // capture for nothing.
    testWidgets('a shader mask is exact under the modes that keep transparency, and named under the rest', (
      WidgetTester tester,
    ) async {
      const exact = <BlendMode>{
        BlendMode.clear,
        BlendMode.dst,
        BlendMode.srcIn,
        BlendMode.dstIn,
        BlendMode.dstOut,
        BlendMode.srcATop,
        BlendMode.modulate,
      };
      for (final BlendMode mode in BlendMode.values) {
        final _Shot shot = await _shoot(tester, _maskOverSmallChild(mode));
        final int differing = await _differing(tester, shot.stock, shot.pass);
        expect(shot.log.errors, isEmpty, reason: mode.name);
        if (exact.contains(mode)) {
          expect(shot.log.unhandledLayers, isEmpty, reason: '${mode.name} keeps transparency and was named');
          expect(differing, 0, reason: mode.name);
        } else {
          expect(shot.log.unhandledLayers, <String>['ShaderMaskLayer'], reason: '${mode.name} went unnamed');
          expect(differing, greaterThan(0), reason: '${mode.name} is named but the pass reproduces it');
        }
        shot.dispose();
      }
    });

    testWidgets('a colour filter under a live alpha is counted as the one known divergence', (
      WidgetTester tester,
    ) async {
      final _Shot alone = await _shoot(
        tester,
        ColorFiltered(colorFilter: const ColorFilter.mode(kRed, BlendMode.modulate), child: _scene()),
      );
      final _Shot folded = await _shoot(
        tester,
        CustomScrollView(
          slivers: <Widget>[
            SliverOpacity(
              opacity: 0.5,
              sliver: SliverToBoxAdapter(
                child: SizedBox.fromSize(
                  size: kArea,
                  child: ColorFiltered(
                    colorFilter: const ColorFilter.mode(kRed, BlendMode.modulate),
                    child: _scene(),
                  ),
                ),
              ),
            ),
          ],
        ),
      );
      expect(alone.log.opacityFoldedIntoFilter, 0, reason: 'no alpha is open above this filter');
      expect(folded.log.opacityFoldedIntoFilter, 1);
      alone.dispose();
      folded.dispose();
    });

    // The engine folds an opacity into an image filter below it as into a
    // colour filter, and a colour filter can travel as an image filter. So an
    // image filter under a live alpha is counted, through a composited boundary
    // and through `pushLayer` alike, and the subtree goes to the stock capture.
    testWidgets('an image filter under a live alpha is counted as folded, on both routes', (
      WidgetTester tester,
    ) async {
      final ui.ImageFilter filter = ui.ImageFilter.compose(
        outer: const ColorFilter.mode(Color(0xFF00FFFF), BlendMode.srcOver),
        inner: ui.ImageFilter.blur(sigmaX: 2, sigmaY: 2),
      );
      final routes = <String, Widget>{
        'a composited boundary': Opacity(
          opacity: 0.5,
          child: ImageFiltered(imageFilter: filter, child: _scene()),
        ),
        'pushLayer': _Pusher(
          route: _Route.offset((Offset o) => OpacityLayer(alpha: 128, offset: o)),
          child: _Pusher(
            route: _Route.offset((Offset o) => ImageFilterLayer(imageFilter: filter, offset: o)),
            child: _scene(),
          ),
        ),
      };
      for (final MapEntry<String, Widget> route in routes.entries) {
        final _Shot shot = await _shoot(tester, route.value);
        expect(shot.log.errors, isEmpty, reason: route.key);
        expect(shot.log.opacityFoldedIntoFilter, 1, reason: '${route.key}: the fold went uncounted');
        shot.dispose();
      }
      // The control: the same filter under no alpha folds nothing.
      final _Shot alone = await _shoot(tester, ImageFiltered(imageFilter: filter, child: _scene()));
      expect(alone.log.opacityFoldedIntoFilter, 0);
      alone.dispose();
    });

    // The fallback, against the same two divergences. A pass given a ratio
    // records a subtree it draws apart from the engine as the engine draws it,
    // its live layer rasterized in place, and says so in `fellBack` rather
    // than in the counters that named the divergence. The fixtures diverge
    // without it, or the arm would pass on a fallback that never ran.
    group('with a fallback ratio', () {
      // A colour filter that paints a transparent destination: the region the
      // engine's fold removes. Composed with a blur for the image-filter route.
      const ColorFilter flood = ColorFilter.mode(Color(0xFF00FFFF), BlendMode.srcOver);
      final Map<String, Widget Function()> folds = <String, Widget Function()>{
        'a composited opacity over an image filter': () => Opacity(
          opacity: 0.5,
          child: ImageFiltered(
            imageFilter: ui.ImageFilter.compose(outer: flood, inner: ui.ImageFilter.blur(sigmaX: 2, sigmaY: 2)),
            child: _placed(const SizedBox.expand()),
          ),
        ),
        'a pushed opacity over a colour filter': () => CustomScrollView(
          slivers: <Widget>[
            SliverOpacity(
              opacity: 0.5,
              sliver: SliverToBoxAdapter(
                child: SizedBox.fromSize(
                  size: kArea,
                  child: ColorFiltered(
                    colorFilter: flood,
                    child: Center(child: SizedBox(width: 30, height: 30, child: _scene())),
                  ),
                ),
              ),
            ),
          ],
        ),
      };
      for (final MapEntry<String, Widget Function()> e in folds.entries) {
        testWidgets('${e.key}: drawn as the engine draws it', (WidgetTester tester) async {
          final _Shot apart = await _shoot(tester, e.value());
          expect(apart.log.opacityFoldedIntoFilter, greaterThan(0));
          // The composited fold diverges on Impeller and on Skia only where it
          // rounds: by a code value on macOS, not at all on Linux or a phone.
          // The pushed one diverges everywhere.
          if (e.key != 'a composited opacity over an image filter' || ui.ImageFilter.isShaderFilterSupported) {
            expect(
              await _differing(tester, apart.stock, apart.pass),
              greaterThan(0),
              reason: 'the fixture does not diverge, so the fallback is not tested',
            );
          }
          apart.dispose();

          final _Shot shot = await _shoot(tester, e.value(), fallback: 1);
          expect(shot.log.errors, isEmpty);
          expect(shot.log.fellBack, <String>['OpacityLayer']);
          expect(shot.log.opacityFoldedIntoFilter, 0, reason: 'a fallen-back fold is still counted');
          expect(shot.liveTreeChanges, isEmpty);
          // A code value, where the pushed opacity's layer is read back at 8
          // bits with its alpha in it and composited once more.
          expect(await _differing(tester, shot.stock, shot.pass, tolerance: 1), 0);
          // The engine layers the fallback built are the ones the next frame
          // retains, and it draws what it drew.
          await tester.pump();
          final ui.Image next = _root().toImageSync();
          expect(await _differing(tester, shot.stock, next), 0, reason: 'the frame after the fallback changed');
          next.dispose();
          shot.dispose();
        });
      }

      testWidgets('a shader mask that paints past its children is drawn as the engine draws it', (
        WidgetTester tester,
      ) async {
        for (final BlendMode mode in <BlendMode>[BlendMode.src, BlendMode.srcOver, BlendMode.plus, BlendMode.screen]) {
          final _Shot shot = await _shoot(tester, _maskOverSmallChild(mode), fallback: 1);
          expect(shot.log.fellBack, <String>['ShaderMaskLayer'], reason: mode.name);
          expect(shot.log.unhandledLayers, isEmpty, reason: '${mode.name}: a fallen-back mask is still named');
          expect(shot.liveTreeChanges, isEmpty, reason: mode.name);
          expect(await _differing(tester, shot.stock, shot.pass), 0, reason: mode.name);
          shot.dispose();
        }
        // A mode the pass reproduces is left to the pass.
        final _Shot exact = await _shoot(tester, _maskOverSmallChild(BlendMode.srcIn), fallback: 1);
        expect(exact.log.fellBack, isEmpty);
        exact.dispose();
      });

      final Map<String, Widget Function(Widget)> backdrops = <String, Widget Function(Widget)>{
        'a backdrop filter': (Widget b) => b,
        'a backdrop filter in a ClipRRect': (Widget b) =>
            ClipRRect(borderRadius: const BorderRadius.all(Radius.circular(12)), child: b),
        'a backdrop filter in a scaled ClipRect': (Widget b) => Transform.scale(scale: 1.5, child: ClipRect(child: b)),
        'a backdrop filter in a ClipPath': (Widget b) => ClipPath(clipper: _TriangleClipper(), child: b),
        'a backdrop filter in a skewed ClipRect': (Widget b) => Transform(
          transform: Matrix4.skewX(0.2),
          child: ClipRect(child: b),
        ),
        'a backdrop filter in a rotated ClipRect': (Widget b) =>
            Transform.rotate(angle: 0.3, child: ClipRect(child: b)),
      };
      for (final MapEntry<String, Widget Function(Widget)> e in backdrops.entries) {
        testWidgets('${e.key} with no layer open above it is drawn through its filter', (WidgetTester tester) async {
          final _Shot apart = await _shoot(tester, _backdropOverScene(e.value));
          expect(apart.log.unhandledLayers, <String>['BackdropFilterLayer']);
          expect(
            await _differing(tester, apart.stock, apart.pass),
            greaterThan(0),
            reason: 'the fixture does not diverge, so the backdrop is not tested',
          );
          apart.dispose();

          final _Shot shot = await _shoot(tester, _backdropOverScene(e.value), fallback: 1);
          expect(shot.log.errors, isEmpty);
          expect(shot.log.unhandledLayers, isEmpty);
          expect(shot.log.fellBack, isEmpty);
          expect(shot.liveTreeChanges, isEmpty);
          expect(await _differing(tester, shot.stock, shot.pass, tolerance: 2), 0);
          shot.dispose();
        });
      }

      testWidgets('a canvas call made before a backdrop filter is drawn as the engine draws it', (
        WidgetTester tester,
      ) async {
        late ui.Image image;
        final ui.PictureRecorder recorder = ui.PictureRecorder();
        Canvas(recorder).drawRect(const Rect.fromLTWH(0, 0, 4, 4), Paint()..color = const Color(0xFFFFFF00));
        image = recorder.endRecording().toImageSync(4, 4);
        addTearDown(image.dispose);
        final _Shot shot = await _shoot(
          tester,
          Stack(
            children: <Widget>[
              _scene(),
              Positioned.fill(child: CustomPaint(painter: _EveryCall(image))),
              Positioned(
                left: 10,
                top: 10,
                width: 40,
                height: 40,
                child: BackdropFilter(
                  filter: ui.ImageFilter.blur(sigmaX: 4, sigmaY: 4),
                  child: const ColoredBox(color: Color(0x40FFFFFF)),
                ),
              ),
            ],
          ),
          fallback: 1,
        );
        expect(shot.log.errors, isEmpty);
        expect(shot.log.unhandledLayers, isEmpty);
        expect(shot.log.fellBack, isEmpty);
        expect(await _differing(tester, shot.stock, shot.pass, tolerance: 2), 0);
        shot.dispose();
      });

      testWidgets('a backdrop filter under an open layer stays named, drawn without its filter', (
        WidgetTester tester,
      ) async {
        final Map<String, Widget Function(Widget)> layers = <String, Widget Function(Widget)>{
          'an opacity': (Widget b) => Opacity(opacity: 0.5, child: b),
          'a colour filter': (Widget b) => ColorFiltered(
            colorFilter: const ColorFilter.mode(Color(0xFF00FFFF), BlendMode.modulate),
            child: b,
          ),
        };
        for (final MapEntry<String, Widget Function(Widget)> e in layers.entries) {
          final _Shot shot = await _shoot(tester, e.value(_backdropOverScene((Widget b) => b)), fallback: 1);
          expect(shot.log.errors, isEmpty, reason: e.key);
          expect(shot.log.unhandledLayers, <String>['BackdropFilterLayer'], reason: e.key);
          expect(shot.log.fellBack, isEmpty, reason: e.key);
          expect(shot.liveTreeChanges, isEmpty, reason: e.key);
          expect(await _differing(tester, shot.stock, shot.pass), greaterThan(0), reason: e.key);
          shot.dispose();
        }
      });

      // The engine would draw what the pass subtracts, and a subtree that
      // holds glass would hold the glass itself.
      testWidgets('a subtree the pass subtracted from is left as the pass drew it', (WidgetTester tester) async {
        final _Shot shot = await _shoot(
          tester,
          folds.values.first(),
          fallback: 1,
          policy: (RenderObject child) =>
              child is RenderConstrainedBox && child.additionalConstraints == const BoxConstraints.expand()
              ? WalkAction.skip
              : WalkAction.paint,
        );
        expect(shot.log.skipped, isNotEmpty, reason: 'the policy skipped nothing, so the arm says nothing');
        expect(shot.log.fellBack, isEmpty);
        expect(shot.log.opacityFoldedIntoFilter, greaterThan(0));
        shot.dispose();
      });
    });

    testWidgets('an opacity pushed without an old layer mints one, and only one, and leaves the tree', (
      WidgetTester tester,
    ) async {
      // `RenderFlow` calls `pushOpacity` with no `oldLayer`, and the return type
      // is non-nullable, so the pass has to make a layer up. That is the event
      // `layersMinted` exists to count; the arm checks the count and that the
      // layer went nowhere live.
      final _Shot flow = await _shoot(
        tester,
        Flow.unwrapped(delegate: const _HalfOpacity(), children: <Widget>[_scene()]),
      );
      final _Shot plain = await _shoot(tester, _scene());
      expect(flow.log.layersMinted, 1);
      expect(flow.liveTreeChanges, isEmpty);
      expect(await _differing(tester, plain.stock, flow.stock), greaterThan(0));
      expect(await _differing(tester, flow.stock, flow.pass), 0);
      flow.dispose();
      plain.dispose();
    });

    testWidgets('a backdrop filter is named as unhandled, and its content still drawn', (WidgetTester tester) async {
      final _Shot shot = await _shoot(tester, _backdropOverScene((Widget b) => b));
      expect(shot.log.unhandledLayers, <String>['BackdropFilterLayer']);
      expect(shot.liveTreeChanges, isEmpty);
      shot.dispose();
    });

    testWidgets('a follower is named as unhandled, and its live offsets survive the pass', (
      WidgetTester tester,
    ) async {
      final link = LayerLink();
      await tester.pumpWidget(
        _mount(
          Stack(
            children: <Widget>[
              _scene(),
              Positioned(
                left: 30,
                top: 40,
                child: CompositedTransformTarget(link: link, child: const SizedBox(width: 10, height: 10)),
              ),
              Positioned(
                left: 0,
                top: 0,
                child: CompositedTransformFollower(
                  link: link,
                  offset: const Offset(5, 5),
                  child: const SizedBox(width: 20, height: 20, child: ColoredBox(color: kGreen)),
                ),
              ),
            ],
          ),
        ),
      );
      final FollowerLayer follower = _layersIn(_root().debugLayer!).whereType<FollowerLayer>().single;
      final Offset? unlinked = follower.unlinkedOffset;
      final Offset? linked = follower.linkedOffset;
      final _Pass pass = _walk(_root());
      expect(pass.log.unhandledLayers, contains('FollowerLayer'));
      expect(follower.unlinkedOffset, unlinked);
      expect(follower.linkedOffset, linked);
      pass.dispose();
    });

    testWidgets('a texture is a hole, logged as added and not as unhandled', (WidgetTester tester) async {
      final _Shot shot = await _shoot(
        tester,
        Stack(
          children: <Widget>[
            _scene(),
            const Positioned(left: 10, top: 10, width: 30, height: 30, child: Texture(textureId: 7)),
          ],
        ),
      );
      expect(shot.log.addedLayers, <String>['TextureLayer']);
      expect(shot.log.unhandledLayers, isEmpty);
      shot.dispose();
    });
  });

  group('pushLayer, one layer type at a time', () {
    // Each entry builds the layer the way the framework's own `push*` does:
    // a clip in the parent's coordinates with the painter at `offset`, an
    // offset-carrying layer with the painter at zero.
    final Map<String, _Route> routes = <String, _Route>{
      for (final Clip clip in <Clip>[Clip.hardEdge, Clip.antiAlias, Clip.antiAliasWithSaveLayer]) ...<String, _Route>{
        'ClipRectLayer ${clip.name}': _Route.at(
          (Offset o) => ClipRectLayer(clipRect: _clip.shift(o), clipBehavior: clip),
        ),
        'ClipRRectLayer ${clip.name}': _Route.at(
          (Offset o) => ClipRRectLayer(
            clipRRect: RRect.fromRectAndRadius(_clip.shift(o), const Radius.circular(12)),
            clipBehavior: clip,
          ),
        ),
        'ClipRSuperellipseLayer ${clip.name}': _Route.at(
          (Offset o) => ClipRSuperellipseLayer(
            clipRSuperellipse: RSuperellipse.fromRectAndRadius(_clip.shift(o), const Radius.circular(12)),
            clipBehavior: clip,
          ),
        ),
        'ClipPathLayer ${clip.name}': _Route.at(
          (Offset o) => ClipPathLayer(clipPath: _Triangle.path(kArea).shift(o), clipBehavior: clip),
        ),
      },
      'TransformLayer': _Route.at(
        (Offset o) =>
            TransformLayer(transform: Matrix4.translationValues(o.dx + 9, o.dy + 5, 0)..scaleByDouble(0.8, 0.8, 1, 1)),
        paintAtOffset: false,
      ),
      'OpacityLayer 128': _Route.offset((Offset o) => OpacityLayer(alpha: 128, offset: o)),
      'ImageFilterLayer': _Route.offset(
        (Offset o) => ImageFilterLayer(
          imageFilter: ui.ImageFilter.matrix(Matrix4.translationValues(7, 3, 0).storage),
          offset: o,
        ),
      ),
      'ColorFilterLayer': _Route.at(
        (Offset o) => ColorFilterLayer(colorFilter: const ColorFilter.mode(Color(0xFFFF00FF), BlendMode.modulate)),
      ),
      'ShaderMaskLayer': _Route.at(
        (Offset o) => ShaderMaskLayer(
          shader: const LinearGradient(
            colors: <Color>[Color(0xFFFFFFFF), Color(0x00FFFFFF)],
          ).createShader(Offset.zero & kArea),
          maskRect: o & kArea,
          blendMode: BlendMode.dstIn,
        ),
      ),
    };

    for (final MapEntry<String, _Route> e in routes.entries) {
      testWidgets('${e.key}: the flattened pass equals the composited frame', (WidgetTester tester) async {
        final _Shot plain = await _shoot(tester, _Pusher(route: null, child: _scene()));
        final _Shot pushed = await _shoot(tester, _Pusher(route: e.value, child: _scene()));
        expect(pushed.log.unhandledLayers, isEmpty);
        expect(pushed.log.errors, isEmpty);
        expect(pushed.liveTreeChanges, isEmpty);
        expect(
          await _differing(tester, plain.stock, pushed.stock),
          greaterThan(0),
          reason: 'the layer changes nothing on screen, so ignoring it would pass',
        );
        expect(await _differing(tester, pushed.stock, pushed.pass), 0);
        plain.dispose();
        pushed.dispose();
      });
    }

    testWidgets('an opacity layer at full alpha and the offset-only layers draw their content in place', (
      WidgetTester tester,
    ) async {
      final _Shot plain = await _shoot(tester, _scene());
      for (final _Route route in <_Route>[
        _Route.offset((Offset o) => OpacityLayer(alpha: 255, offset: o)),
        _Route.offset((Offset o) => OffsetLayer(offset: o)),
        _Route.offset((Offset o) => LeaderLayer(link: LayerLink(), offset: o)),
        _Route.at((Offset o) => AnnotatedRegionLayer<Object>(Object())),
        _Route.at((Offset o) => ContainerLayer()),
      ]) {
        final _Shot pushed = await _shoot(tester, _Pusher(route: route, walkOnly: true, child: _scene()));
        expect(pushed.log.unhandledLayers, isEmpty);
        expect(await _differing(tester, plain.stock, pushed.pass), 0, reason: '${route.make(Offset.zero)}');
        pushed.dispose();
      }
      plain.dispose();
    });

    // The engine adds no layer for an opacity at full alpha, so a child that
    // blends with what is under it reaches the page: `clear` punches through
    // it. In an offscreen layer of the pass's own it would clear nothing.
    testWidgets('pushOpacity at full alpha opens no layer: a child that clears punches through the page', (
      WidgetTester tester,
    ) async {
      final _Shot plain = await _shoot(tester, _scene());
      final _Shot pushed = await _shoot(
        tester,
        _OpacityPusher(
          alpha: 255,
          child: const CustomPaint(size: kArea, painter: _Clearing()),
        ),
      );
      expect(pushed.log.errors, isEmpty);
      expect(
        await _differing(tester, plain.stock, pushed.stock),
        greaterThan(0),
        reason: 'the fixture cannot tell a punched page from an intact one',
      );
      expect(await _differing(tester, pushed.stock, pushed.pass), 0);
      plain.dispose();
      pushed.dispose();
    });

    testWidgets('a layer whose effect was never set draws its content unaltered', (WidgetTester tester) async {
      // The framework would assert at composite time on most of these, which is
      // why they are handed to the pass alone: a custom render object that sets
      // its layer's fields late must not crash the walk or invent an effect.
      final _Shot plain = await _shoot(tester, _scene());
      final List<ContainerLayer Function()> unset = <ContainerLayer Function()>[
        ClipRectLayer.new,
        ClipRRectLayer.new,
        ClipRSuperellipseLayer.new,
        ClipPathLayer.new,
        TransformLayer.new,
        ImageFilterLayer.new,
        ColorFilterLayer.new,
        ShaderMaskLayer.new,
      ];
      for (final ContainerLayer Function() make in unset) {
        final _Shot pushed = await _shoot(
          tester,
          _Pusher(route: _Route.at((Offset _) => make()), walkOnly: true, child: _scene()),
        );
        expect(pushed.log.unhandledLayers, isEmpty, reason: '${make().runtimeType}');
        expect(pushed.log.errors, isEmpty);
        expect(await _differing(tester, plain.stock, pushed.pass), 0, reason: '${make().runtimeType}');
        pushed.dispose();
      }
      plain.dispose();
    });

    // `pushLayer` raises the alpha depth as `pushOpacity` and a composited
    // opacity boundary do, so a colour filter under an opacity layer pushed this
    // way is counted in `opacityFoldedIntoFilter` — the counter whose non-zero
    // value sends the subtree to the stock capture. No framework widget pushes
    // an `OpacityLayer` through `pushLayer`; a custom render object may.
    testWidgets(
      'a colour filter under an opacity layer pushed through pushLayer is counted as folded',
      (WidgetTester tester) async {
        final _Shot shot = await _shoot(
          tester,
          _Pusher(
            route: _Route.offset((Offset o) => OpacityLayer(alpha: 128, offset: o)),
            child: ColorFiltered(colorFilter: const ColorFilter.mode(kRed, BlendMode.modulate), child: _scene()),
          ),
        );
        expect(shot.log.opacityFoldedIntoFilter, 1);
        shot.dispose();
      },
    );
    // Alpha 255 is no live alpha on any route: a colour filter under it folds
    // nothing, so nothing is counted and the subtree keeps the pass (#18).
    testWidgets('a colour filter under full alpha is not counted as folded, on any route', (
      WidgetTester tester,
    ) async {
      Widget filtered() => ColorFiltered(
        colorFilter: const ColorFilter.mode(kRed, BlendMode.modulate),
        child: _scene(),
      );
      final routes = <String, Widget>{
        'pushOpacity': _OpacityPusher(alpha: 255, child: filtered()),
        'pushLayer': _Pusher(
          route: _Route.offset((Offset o) => OpacityLayer(alpha: 255, offset: o)),
          child: filtered(),
        ),
        'a composited boundary': FadeTransition(opacity: const AlwaysStoppedAnimation<double>(1), child: filtered()),
      };
      for (final MapEntry<String, Widget> route in routes.entries) {
        final _Shot shot = await _shoot(tester, route.value);
        expect(shot.log.errors, isEmpty, reason: route.key);
        expect(shot.log.opacityFoldedIntoFilter, 0, reason: '${route.key}: full alpha was counted as open');
        expect(await _differing(tester, shot.stock, shot.pass), 0, reason: route.key);
        shot.dispose();
      }
      // The control: the same pushOpacity at a live alpha is counted.
      final _Shot live = await _shoot(tester, _OpacityPusher(alpha: 128, child: filtered()));
      expect(live.log.opacityFoldedIntoFilter, 1);
      live.dispose();
    });

    // The other end of the same rule. At alpha 0 nothing under the opacity is
    // drawn, by the engine or by the pass, so there is nothing for a fold to
    // change: `Opacity(0)` and `FadeTransition(0)` count nothing because they
    // do not paint their child, and the routes that do paint it must agree.
    testWidgets('a colour filter under zero alpha is not counted as folded, on any route', (
      WidgetTester tester,
    ) async {
      Widget filtered() => ColorFiltered(
        colorFilter: const ColorFilter.mode(kRed, BlendMode.srcOver),
        child: _scene(),
      );
      final routes = <String, Widget>{
        'pushOpacity': _OpacityPusher(alpha: 0, child: filtered()),
        'pushLayer': _Pusher(
          route: _Route.offset((Offset o) => OpacityLayer(alpha: 0, offset: o)),
          child: filtered(),
        ),
        'a composited boundary': _AlphaBoundary(alpha: 0, child: filtered()),
      };
      for (final MapEntry<String, Widget> route in routes.entries) {
        final _Shot shot = await _shoot(tester, route.value);
        expect(shot.log.errors, isEmpty, reason: route.key);
        expect(shot.log.opacityFoldedIntoFilter, 0, reason: '${route.key}: zero alpha was counted as open');
        expect(await _differing(tester, shot.stock, shot.pass), 0, reason: route.key);
        // Still walked, so a marker under it is still seen.
        expect(shot.log.visited, greaterThan(4), reason: '${route.key}: the subtree was skipped');
        shot.dispose();
      }
    });

    // `compositedEffectsApplied` counts an opacity or an image filter the pass
    // applied, by the same rule whichever route brought it.
    testWidgets('an opacity or image filter is counted when it is applied, whatever the route', (
      WidgetTester tester,
    ) async {
      final ui.ImageFilter blur = ui.ImageFilter.blur(sigmaX: 2, sigmaY: 2);
      final cases = <String, (Widget, int)>{
        'pushOpacity 128': (_OpacityPusher(alpha: 128, child: _scene()), 1),
        'pushOpacity 0': (_OpacityPusher(alpha: 0, child: _scene()), 1),
        'pushOpacity 255': (_OpacityPusher(alpha: 255, child: _scene()), 0),
        'pushLayer opacity 128': (
          _Pusher(
            route: _Route.offset((Offset o) => OpacityLayer(alpha: 128, offset: o)),
            child: _scene(),
          ),
          1,
        ),
        'pushLayer opacity 0': (
          _Pusher(
            route: _Route.offset((Offset o) => OpacityLayer(alpha: 0, offset: o)),
            child: _scene(),
          ),
          1,
        ),
        'pushLayer opacity 255': (
          _Pusher(
            route: _Route.offset((Offset o) => OpacityLayer(alpha: 255, offset: o)),
            child: _scene(),
          ),
          0,
        ),
        'pushLayer image filter': (
          _Pusher(
            route: _Route.offset((Offset o) => ImageFilterLayer(imageFilter: blur, offset: o)),
            child: _scene(),
          ),
          1,
        ),
        'composited opacity 128': (_AlphaBoundary(alpha: 128, child: _scene()), 1),
        'composited opacity 0': (_AlphaBoundary(alpha: 0, child: _scene()), 1),
        'composited opacity 255': (_AlphaBoundary(alpha: 255, child: _scene()), 0),
        'composited image filter': (ImageFiltered(imageFilter: blur, child: _scene()), 1),
      };
      for (final MapEntry<String, (Widget, int)> c in cases.entries) {
        final _Shot shot = await _shoot(tester, c.value.$1);
        expect(shot.log.errors, isEmpty, reason: c.key);
        expect(shot.log.compositedEffectsApplied, c.value.$2, reason: c.key);
        shot.dispose();
      }
    });
  });

  group('the bookkeeping routes', () {
    testWidgets('addLayer of a layer with no hole semantics, appendLayer and createChildContext are each named', (
      WidgetTester tester,
    ) async {
      final _Shot shot = await _shoot(tester, _Stray(child: _scene()));
      expect(shot.log.addedLayers, <String>['PictureLayer']);
      expect(shot.log.unhandledLayers, <String>['PictureLayer', 'appendLayer:PictureLayer']);
      expect(shot.log.childContextsRequested, <String>['OffsetLayer']);
      shot.dispose();
    });

    testWidgets('a colour filter pushed with no old layer mints one; a painter that leaves saves open is closed', (
      WidgetTester tester,
    ) async {
      final _Shot plain = await _shoot(tester, _scene());
      final _Shot shot = await _shoot(tester, _Careless(child: _scene()));
      expect(shot.log.layersMinted, 1, reason: 'the minted colour-filter layer went uncounted');
      expect(shot.log.errors, isEmpty);
      // The careless painter clips to a corner and never restores; if the walk
      // did not close it, the rest of the scene would be cut to that corner.
      expect(await _differing(tester, plain.stock, shot.pass), 0);
      expect(shot.liveTreeChanges, isEmpty);
      plain.dispose();
      shot.dispose();
    });

    testWidgets('a throwing paint is logged, and its unbalanced clip does not reach the next sibling', (
      WidgetTester tester,
    ) async {
      final _Shot clean = await _shoot(
        tester,
        Stack(children: <Widget>[_scene(), const _Thrower(), const _Sibling()]),
      );
      expect(clean.log.errors, hasLength(1));
      expect(clean.log.errors.single, startsWith('_RenderThrower: '));
      expect(clean.log.errors.single, contains('walk-only failure'));
      // The thrower draws nothing on screen, so the frame without its failure
      // is the frame the pass has to equal. The sibling is outside the clip the
      // thrower left open, which is what makes a leaked clip a visible miss.
      expect(await _differing(tester, clean.stock, clean.pass), 0);
      expect(clean.liveTreeChanges, isEmpty);
      clean.dispose();
    });

    testWidgets('an opacity whose painter throws leaves no alpha open for the filters after it', (
      WidgetTester tester,
    ) async {
      // The throw is caught by the boundary walk, past `pushOpacity`; the depth
      // it raised has to come down on the way out, or the sibling's filter —
      // under no alpha at all — is counted as folded.
      final _Shot shot = await _shoot(
        tester,
        Stack(
          children: <Widget>[
            const _OpacityThrower(),
            ColorFiltered(colorFilter: const ColorFilter.mode(kRed, BlendMode.modulate), child: _scene()),
          ],
        ),
      );
      expect(shot.log.errors, hasLength(1));
      expect(shot.log.opacityFoldedIntoFilter, 0, reason: 'the thrown opacity was still counted as open');
      shot.dispose();
    });

    testWidgets('a substituted node is a placeholder of its own paint bounds, in the given colour', (
      WidgetTester tester,
    ) async {
      const Color stub = Color(0xFF808080);
      // The control is the engine drawing a box of that colour where the
      // substituted node stood: offset, size and colour in one comparison.
      final _Shot reference = await _shoot(tester, _placed(const ColoredBox(color: stub)));
      final _Shot substituted = await _shoot(
        tester,
        _placed(const _Unreadable()),
        policy: (RenderObject o) => o is _RenderUnreadable ? WalkAction.substitute : WalkAction.paint,
      );
      expect(substituted.log.substituted, <String>['_RenderUnreadable']);
      expect(await _differing(tester, reference.stock, substituted.pass), 0);
      expect(
        await _differing(tester, substituted.stock, substituted.pass),
        greaterThan(0),
        reason: 'the node itself paints something else, so the stub is what was drawn',
      );
      reference.dispose();
      substituted.dispose();
    });

    test('summary reports every counter under its report key', () {
      final log = WalkLog()
        ..visited = 4
        ..boundariesCrossed = 1
        ..compositedEffectsApplied = 2
        ..layersMinted = 3
        ..opacityFoldedIntoFilter = 5
        ..unhandledLayers.add('BackdropFilterLayer')
        ..addedLayers.add('TextureLayer')
        ..substituted.add('RenderX')
        ..skipped.add('RenderY')
        ..proxyRoles[GlassProxyRole.hidden] = 2
        ..errors.add('RenderZ: boom')
        ..childContextsRequested.add('OffsetLayer');
      expect(log.summary(), <String, Object>{
        'visited': 4,
        'boundaries_crossed': 1,
        'composited_effects_applied': 2,
        'layers_minted': 3,
        'opacity_folded_into_filter': 5,
        'unhandled_layers': <String>['BackdropFilterLayer'],
        'fell_back': <String>[],
        'added_layers': <String>['TextureLayer'],
        'substituted': <String>['RenderX'],
        'skipped': <String>['RenderY'],
        'proxy_roles': <String, int>{'hidden': 2},
        'errors': <String>['RenderZ: boom'],
        'child_contexts_requested': <String>['OffsetLayer'],
      });
    });

    test('a context made without a log gets a fresh one per context', () {
      final a = ProxyWalkContext(OffsetLayer(), Offset.zero & kArea);
      final b = ProxyWalkContext(OffsetLayer(), Offset.zero & kArea);
      expect(a.log, isNot(same(b.log)));
      expect(a.log.visited, 0);
      expect(a.placeholderColor, const Color(0xFF808080));
      expect(a.policy(RenderConstrainedBox(additionalConstraints: const BoxConstraints())), WalkAction.paint);
    });
  });
}

// ---------------------------------------------------------------------------
// Fixtures.
// ---------------------------------------------------------------------------

const Rect _clip = Rect.fromLTWH(15, 20, 80, 70);

/// Asymmetric on purpose: a transform, a clip or a mask that was applied in the
/// wrong place moves colour across a boundary instead of within one colour.
Widget _scene() => SizedBox.fromSize(
  size: kArea,
  child: const Stack(
    children: <Widget>[
      Positioned.fill(child: ColoredBox(color: kBlue)),
      Positioned(left: 0, top: 0, width: 70, height: 50, child: ColoredBox(color: kRed)),
      Positioned(left: 50, top: 60, width: 70, height: 60, child: ColoredBox(color: kGreen)),
    ],
  ),
);

/// A 60 x 60 shader mask at (30, 20) whose child paints only its top-left
/// 20 x 20.
///
/// The gradient is one opaque colour across everything the child covers: Skia
/// dithers a gradient by device position, and a layer whose origin differs from
/// the engine's moves the dither by a code value wherever the blend leaves a
/// fraction, which is a different question from where the mask paints.
Widget _maskOverSmallChild(BlendMode mode) => Padding(
  padding: const EdgeInsets.only(left: 30, top: 20),
  child: Align(
    alignment: Alignment.topLeft,
    child: SizedBox(
      width: 60,
      height: 60,
      child: ShaderMask(
        shaderCallback: (Rect r) => const LinearGradient(
          colors: <Color>[Color(0xFFFFE000), Color(0xFFFFE000), Color(0x802040FF), Color(0x802040FF)],
          stops: <double>[0, 0.5, 0.5, 1],
        ).createShader(r),
        blendMode: mode,
        child: const Align(
          alignment: Alignment.topLeft,
          child: SizedBox(width: 20, height: 20, child: ColoredBox(color: kRed)),
        ),
      ),
    ),
  ),
);

Widget _backdropOverScene(Widget Function(Widget backdrop) around) => Stack(
  children: <Widget>[
    _scene(),
    Positioned(
      left: 10,
      top: 10,
      width: 40,
      height: 40,
      child: around(
        BackdropFilter(
          filter: ui.ImageFilter.blur(sigmaX: 4, sigmaY: 4),
          child: const ColoredBox(color: Color(0x40FFFFFF)),
        ),
      ),
    ),
  ],
);

Widget _placed(Widget child) => Stack(
  children: <Widget>[
    _scene(),
    Positioned(left: 23, top: 31, width: 41, height: 27, child: child),
  ],
);

class _Triangle extends CustomClipper<Path> {
  const _Triangle();

  static Path path(Size size) => Path()
    ..moveTo(size.width * 0.1, 0)
    ..lineTo(size.width, size.height * 0.3)
    ..lineTo(size.width * 0.4, size.height)
    ..close();

  @override
  Path getClip(Size size) => path(size);

  @override
  bool shouldReclip(_Triangle oldClipper) => false;
}

class _HalfOpacity extends FlowDelegate {
  const _HalfOpacity();

  @override
  void paintChildren(FlowPaintingContext context) => context.paintChild(0, opacity: 0.5);

  @override
  bool shouldRepaint(_HalfOpacity oldDelegate) => false;
}

/// How [_Pusher] hands a layer to `pushLayer`.
class _Route {
  /// The layer carries the offset in its own geometry; the painter runs at it.
  _Route.at(this.make, {this.paintAtOffset = true});

  /// The layer carries the offset as its `offset`; the painter runs at zero.
  _Route.offset(this.make) : paintAtOffset = false;

  final ContainerLayer Function(Offset offset) make;
  final bool paintAtOffset;
}

/// Pushes one layer through `pushLayer` around its child — on screen too,
/// unless [walkOnly], so the engine's composite is the control.
class _Pusher extends SingleChildRenderObjectWidget {
  const _Pusher({required this.route, this.walkOnly = false, super.child});

  final _Route? route;
  final bool walkOnly;

  @override
  RenderObject createRenderObject(BuildContext context) => _RenderPusher(route, walkOnly);
}

class _RenderPusher extends RenderProxyBox {
  _RenderPusher(this.route, this.walkOnly);

  final _Route? route;
  final bool walkOnly;

  // Owned here so the on-screen layer is replaced, not leaked, on every paint.
  final LayerHandle<ContainerLayer> _handle = LayerHandle<ContainerLayer>();

  @override
  bool get alwaysNeedsCompositing => route != null && !walkOnly;

  @override
  void paint(PaintingContext context, Offset offset) {
    final _Route? r = route;
    if (r == null || (walkOnly && context is! ProxyWalkContext)) {
      super.paint(context, offset);
      return;
    }
    final ContainerLayer layer = r.make(offset);
    if (context is! ProxyWalkContext) {
      _handle.layer = layer;
    }
    context.pushLayer(layer, super.paint, r.paintAtOffset ? offset : Offset.zero);
  }

  @override
  void dispose() {
    _handle.layer = null;
    super.dispose();
  }
}

/// Pushes its child through `pushOpacity` at [alpha], on screen and in the
/// pass alike.
class _OpacityPusher extends SingleChildRenderObjectWidget {
  const _OpacityPusher({required this.alpha, super.child});

  final int alpha;

  @override
  RenderObject createRenderObject(BuildContext context) => _RenderOpacityPusher(alpha);
}

class _RenderOpacityPusher extends RenderProxyBox {
  _RenderOpacityPusher(this.alpha);

  final int alpha;

  @override
  bool get alwaysNeedsCompositing => true;

  @override
  void paint(PaintingContext context, Offset offset) {
    layer = context.pushOpacity(offset, alpha, super.paint, oldLayer: layer as OpacityLayer?);
  }
}

/// Clears a rect of whatever is under it.
class _Clearing extends CustomPainter {
  const _Clearing();

  @override
  void paint(Canvas canvas, Size size) {
    canvas.drawRect(const Rect.fromLTWH(20, 20, 60, 40), Paint()..blendMode = BlendMode.clear);
  }

  @override
  bool shouldRepaint(_Clearing oldDelegate) => false;
}

/// A repaint boundary whose composited layer is an opacity at [alpha], as
/// `RenderOpacity`'s is, but at any alpha: the framework's own boundaries stop
/// painting their child at 0, and this one goes on.
class _AlphaBoundary extends SingleChildRenderObjectWidget {
  const _AlphaBoundary({required this.alpha, super.child});

  final int alpha;

  @override
  RenderObject createRenderObject(BuildContext context) => _RenderAlphaBoundary(alpha);
}

class _RenderAlphaBoundary extends RenderProxyBox {
  _RenderAlphaBoundary(this.alpha);

  final int alpha;

  @override
  bool get isRepaintBoundary => true;

  @override
  OffsetLayer updateCompositedLayer({required covariant OpacityLayer? oldLayer}) =>
      (oldLayer ?? OpacityLayer())..alpha = alpha;
}

/// Reaches the three routes the pass overrides only to record that they were
/// reached. Draws nothing on screen.
class _Stray extends SingleChildRenderObjectWidget {
  const _Stray({super.child});

  @override
  RenderObject createRenderObject(BuildContext context) => _RenderStray();
}

class _RenderStray extends RenderProxyBox {
  @override
  void paint(PaintingContext context, Offset offset) {
    super.paint(context, offset);
    if (context is ProxyWalkContext) {
      context.addLayer(PictureLayer(Offset.zero & size));
      // ignore: invalid_use_of_protected_member
      context.appendLayer(PictureLayer(Offset.zero & size));
      // ignore: invalid_use_of_protected_member
      expect(identical(context.createChildContext(OffsetLayer(), Offset.zero & size), context), isTrue);
    }
  }
}

/// Inside the pass only: a colour filter pushed with no layer to reuse, and a
/// `pushLayer` painter that opens a clip and never restores it.
class _Careless extends SingleChildRenderObjectWidget {
  const _Careless({super.child});

  @override
  RenderObject createRenderObject(BuildContext context) => _RenderCareless();
}

class _RenderCareless extends RenderProxyBox {
  @override
  void paint(PaintingContext context, Offset offset) {
    if (context is! ProxyWalkContext) {
      super.paint(context, offset);
      return;
    }
    // The identity matrix: the filter changes no pixel, so the frame is the
    // control and only the count can move.
    context.pushColorFilter(offset, const ColorFilter.matrix(_identity), (PaintingContext c, Offset o) {});
    context.pushLayer(OffsetLayer(), (PaintingContext c, Offset o) {
      c.canvas
        ..save()
        ..clipRect(const Rect.fromLTWH(0, 0, 4, 4));
    }, offset);
    super.paint(context, offset);
  }
}

const List<double> _identity = <double>[1, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 1, 0];

/// Opens a clip and throws, but only inside the pass: on screen it is a
/// well-behaved empty box.
class _Thrower extends LeafRenderObjectWidget {
  const _Thrower();

  @override
  RenderObject createRenderObject(BuildContext context) => _RenderThrower();
}

class _RenderThrower extends RenderBox {
  @override
  void performLayout() => size = constraints.biggest;

  @override
  void paint(PaintingContext context, Offset offset) {
    if (context is ProxyWalkContext) {
      context.canvas
        ..save()
        ..clipRect(const Rect.fromLTWH(0, 0, 5, 5));
      throw StateError('walk-only failure');
    }
  }
}

/// Inside the pass only: an opacity whose painter throws. On screen it is an
/// empty box.
class _OpacityThrower extends LeafRenderObjectWidget {
  const _OpacityThrower();

  @override
  RenderObject createRenderObject(BuildContext context) => _RenderOpacityThrower();
}

class _RenderOpacityThrower extends RenderBox {
  @override
  void performLayout() => size = constraints.biggest;

  @override
  void paint(PaintingContext context, Offset offset) {
    if (context is ProxyWalkContext) {
      context.pushOpacity(offset, 128, (PaintingContext c, Offset o) => throw StateError('walk-only failure'));
    }
  }
}

class _Sibling extends StatelessWidget {
  const _Sibling();

  @override
  Widget build(BuildContext context) => const Positioned(
    left: 60,
    top: 10,
    width: 40,
    height: 40,
    child: ColoredBox(color: Color(0xFFFFE000)),
  );
}

/// Paints a distinctive pattern of its own, so a stub can be told from it.
class _Unreadable extends LeafRenderObjectWidget {
  const _Unreadable();

  @override
  RenderObject createRenderObject(BuildContext context) => _RenderUnreadable();
}

class _RenderUnreadable extends RenderBox {
  @override
  void performLayout() => size = constraints.biggest;

  @override
  void paint(PaintingContext context, Offset offset) {
    context.canvas.drawRect(offset & size, Paint()..color = const Color(0xFFFF00FF));
  }
}

// ---------------------------------------------------------------------------
// The two captures, and the comparison.
// ---------------------------------------------------------------------------

final GlobalKey _boundaryKey = GlobalKey();

Widget _mount(Widget child) => Directionality(
  textDirection: TextDirection.ltr,
  child: Align(
    alignment: Alignment.topLeft,
    child: RepaintBoundary(
      key: _boundaryKey,
      child: SizedBox.fromSize(
        size: kArea,
        child: ColoredBox(color: kPage, child: child),
      ),
    ),
  ),
);

RenderRepaintBoundary _root() => _boundaryKey.currentContext!.findRenderObject()! as RenderRepaintBoundary;

Iterable<Layer> _layersIn(Layer layer) sync* {
  yield layer;
  if (layer is ContainerLayer) {
    for (Layer? c = layer.firstChild; c != null; c = c.nextSibling) {
      yield* _layersIn(c);
    }
  }
}

class _Pass {
  _Pass(this._handle, this.image, this.log);

  final LayerHandle<OffsetLayer> _handle;
  final ui.Image image;
  final WalkLog log;

  void dispose() {
    image.dispose();
    _handle.layer = null;
  }
}

_Pass _walk(RenderObject root, {WalkPolicy policy = paintEverything, double? fallback}) {
  final handle = LayerHandle<OffsetLayer>()..layer = OffsetLayer();
  final log = WalkLog();
  ProxyWalkContext(handle.layer!, Offset.zero & kArea, log: log, policy: policy, fallbackPixelRatio: fallback)
    ..paintChild(root, Offset.zero)
    ..finish();
  return _Pass(handle, handle.layer!.toImageSync(Offset.zero & kArea), log);
}

class _Shot {
  _Shot(this.stock, this._pass, this.liveTreeChanges);

  final ui.Image stock;
  final _Pass _pass;
  final List<String> liveTreeChanges;

  ui.Image get pass => _pass.image;
  WalkLog get log => _pass.log;

  void dispose() {
    stock.dispose();
    _pass.dispose();
  }
}

/// The engine's capture of [child] and one pass over the same tree, plus what
/// the pass changed in the live tree (which must be nothing).
Future<_Shot> _shoot(
  WidgetTester tester,
  Widget child, {
  WalkPolicy policy = paintEverything,
  double? fallback,
}) async {
  // A fresh key per shot: the fixtures' render objects take their route at
  // creation and have no `updateRenderObject`, so a reused element would keep
  // the previous shot's.
  await tester.pumpWidget(_mount(KeyedSubtree(key: UniqueKey(), child: child)));
  await tester.pumpAndSettle();
  final RenderRepaintBoundary root = _root();
  final ui.Image stock = root.toImageSync();
  final TreeSnapshot before = TreeSnapshot.of(root);
  final _Pass pass = _walk(root, policy: policy, fallback: fallback);
  final List<String> changes = TreeSnapshot.of(root).diffFrom(before);
  return _Shot(stock, pass, changes);
}

/// Pixels of [a] and [b] apart by more than [tolerance] in any channel.
Future<int> _differing(WidgetTester tester, ui.Image a, ui.Image b, {int tolerance = 0}) async {
  expect(a.width, b.width);
  expect(a.height, b.height);
  var n = 0;
  await tester.runAsync(() async {
    final ByteData? da = await a.toByteData();
    final ByteData? db = await b.toByteData();
    if (da == null || db == null) {
      throw StateError('an image came back without bytes');
    }
    final Uint8List pa = da.buffer.asUint8List();
    final Uint8List pb = db.buffer.asUint8List();
    for (var i = 0; i < pa.length; i += 4) {
      if ((pa[i] - pb[i]).abs() > tolerance ||
          (pa[i + 1] - pb[i + 1]).abs() > tolerance ||
          (pa[i + 2] - pb[i + 2]).abs() > tolerance ||
          (pa[i + 3] - pb[i + 3]).abs() > tolerance) {
        n++;
      }
    }
  });
  return n;
}

class _TriangleClipper extends CustomClipper<Path> {
  @override
  Path getClip(Size size) => Path()
    ..moveTo(0, size.height)
    ..lineTo(size.width, size.height)
    ..lineTo(size.width / 2, 0)
    ..close();

  @override
  bool shouldReclip(_TriangleClipper oldClipper) => false;
}

class _EveryCall extends CustomPainter {
  const _EveryCall(this.image);

  final ui.Image image;

  @override
  void paint(Canvas canvas, Size size) {
    final Paint paint = Paint()..color = const Color(0x80FF00FF);
    final int count = canvas.getSaveCount();
    canvas.save();
    canvas.translate(5, 5);
    canvas.scale(1.1, 0.9);
    canvas.rotate(0.05);
    canvas.skew(0.05, 0.02);
    canvas.transform(Matrix4.identity().storage);
    canvas.clipRect(const Rect.fromLTWH(0, 0, 100, 100));
    canvas.clipRRect(RRect.fromRectXY(const Rect.fromLTWH(0, 0, 100, 100), 8, 8));
    canvas.clipPath(Path()..addOval(const Rect.fromLTWH(0, 0, 100, 100)));
    canvas.clipRSuperellipse(RSuperellipse.fromRectXY(const Rect.fromLTWH(0, 0, 100, 100), 8, 8));
    canvas.getLocalClipBounds();
    canvas.getDestinationClipBounds();
    canvas.getTransform();
    canvas.drawColor(const Color(0x10FF0000), BlendMode.srcOver);
    canvas.drawPaint(Paint()..color = const Color(0x10 << 24 | 0x0000FF));
    canvas.drawLine(const Offset(0, 0), const Offset(40, 40), paint);
    canvas.drawRect(const Rect.fromLTWH(2, 2, 20, 20), paint);
    canvas.drawRRect(RRect.fromRectXY(const Rect.fromLTWH(4, 4, 20, 20), 4, 4), paint);
    canvas.drawDRRect(
      RRect.fromRectXY(const Rect.fromLTWH(6, 6, 30, 30), 4, 4),
      RRect.fromRectXY(const Rect.fromLTWH(10, 10, 20, 20), 2, 2),
      paint,
    );
    canvas.drawRSuperellipse(RSuperellipse.fromRectXY(const Rect.fromLTWH(8, 8, 20, 20), 4, 4), paint);
    canvas.drawOval(const Rect.fromLTWH(10, 10, 30, 20), paint);
    canvas.drawCircle(const Offset(30, 30), 8, paint);
    canvas.drawArc(const Rect.fromLTWH(12, 12, 30, 30), 0, 2, true, paint);
    canvas.drawPath(Path()..addRect(const Rect.fromLTWH(14, 14, 10, 10)), paint);
    canvas.drawImage(image, const Offset(60, 60), paint);
    canvas.drawImageRect(image, const Rect.fromLTWH(0, 0, 4, 4), const Rect.fromLTWH(70, 60, 8, 8), paint);
    canvas.drawImageNine(image, const Rect.fromLTWH(1, 1, 2, 2), const Rect.fromLTWH(80, 60, 12, 12), paint);
    canvas.drawPoints(ui.PointMode.points, const <Offset>[Offset(90, 90), Offset(95, 95)], paint..strokeWidth = 3);
    canvas.drawRawPoints(ui.PointMode.lines, Float32List.fromList(<double>[90, 100, 100, 110]), paint);
    canvas.drawVertices(
      ui.Vertices(
        ui.VertexMode.triangles,
        const <Offset>[Offset(100, 10), Offset(120, 10), Offset(110, 30)],
        colors: const <Color>[kRed, kGreen, kBlue],
      ),
      BlendMode.srcOver,
      paint,
    );
    canvas.drawAtlas(
      image,
      <RSTransform>[
        RSTransform.fromComponents(rotation: 0, scale: 1, anchorX: 0, anchorY: 0, translateX: 100, translateY: 40),
      ],
      const <Rect>[Rect.fromLTWH(0, 0, 4, 4)],
      null,
      null,
      null,
      paint,
    );
    canvas.drawRawAtlas(
      image,
      Float32List.fromList(<double>[1, 0, 110, 40]),
      Float32List.fromList(<double>[0, 0, 4, 4]),
      null,
      null,
      null,
      paint,
    );
    final ui.PictureRecorder recorder = ui.PictureRecorder();
    Canvas(recorder).drawRect(const Rect.fromLTWH(0, 0, 6, 6), Paint()..color = const Color(0xFF00FFFF));
    final ui.Picture picture = recorder.endRecording();
    canvas.drawPicture(picture);
    picture.dispose();
    final ui.ParagraphBuilder builder = ui.ParagraphBuilder(ui.ParagraphStyle())..addText('g');
    final ui.Paragraph paragraph = builder.build()..layout(const ui.ParagraphConstraints(width: 40));
    canvas.drawParagraph(paragraph, const Offset(20, 80));
    canvas.drawShadow(Path()..addRect(const Rect.fromLTWH(40, 80, 20, 20)), const Color(0xFF000000), 4, false);
    canvas.saveLayer(const Rect.fromLTWH(0, 0, 60, 60), Paint()..color = const Color(0x80FFFFFF));
    canvas.drawRect(const Rect.fromLTWH(0, 0, 30, 30), paint);
    canvas.restore();
    canvas.restoreToCount(count);
  }

  @override
  bool shouldRepaint(_EveryCall oldDelegate) => false;
}
